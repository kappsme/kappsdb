-- =====================================================================
-- SQL_DDL_DML_UPDATES.sql
-- Bitácora de cambios (DDL/DML) a la base de datos de KAPPS.
-- Convención:
--   * Una sección por cambio, con fecha (AAAA-MM-DD) y motivo.
--   * Scripts idempotentes: se pueden correr más de una vez sin duplicar datos.
--   * Los cambios nuevos se agregan al FINAL del archivo, nunca se editan los anteriores.
--   * Esquemas (desde 2026-11-20 el sandbox ya no comparte kapps_db con producción):
--       producción: tx + kapps_db        sandbox: tx_pre + kapps_db_pre
--   * Las tablas de datos NUNCA llevan el esquema escrito (nada de tx.tabla ni
--     table_schema = 'tx'): se usa la base seleccionada (USE tx; o USE tx_pre;)
--     y DATABASE(). Así el mismo script sirve para producción y para el sandbox.
--   * Las de administración se escriben SIEMPRE como kapps_db.tabla (y
--     table_schema = 'kapps_db'). Para el sandbox se traduce con
--     ./sql_ambiente.sh kapps_db_pre > updates_pre.sql  y se corre con tx_pre
--     seleccionada. Las apps hacen la misma traducción con MYSQL_DB_KAPPS.
-- =====================================================================



-- ---------------------------------------------------------------------
-- 2026-11-06  Mapeo de productos KAPP <-> PARLEVEL (por tenant)
--   PARLEVEL entrega un archivo con movimientos de inventario, pero sus
--   identificadores no coinciden con los de KAPPS. Esta tabla guarda, para
--   cada KAPP (tenant), a qué producto de KAPPS corresponde cada nombre de
--   producto de PARLEVEL.
--
--   Los productos NO están en una tabla propia: son registros de tx.elementos
--   con id_module_cat = 3 (INVENTARIO) cuyos datos (nombre, marca, categoría...)
--   están en tx.elementos_datos, definidos por tx.ctz (pantalla 1 = PRODUCTO).
--   El nombre del producto es el campo ctz.id_ctz_base = 1 ('PRODUCTO').
--
--   Reglas:
--     * kapp_id identifica al tenant (= tx.elementos.id_kapp).
--     * producto_id = tx.elementos.id (con FK; elementos es InnoDB).
--     * Un nombre de PARLEVEL se asigna a UN solo producto por KAPP
--       (UNIQUE kapp_id + parlevel_nombre).
--     * Un producto de KAPPS puede tener varios nombres en PARLEVEL (alias).
--     * Que el elemento pertenezca realmente a kapp_id y sea un producto
--       (no un lote) lo valida la aplicación.
--   NOTA: si una versión anterior de esta tabla (producto_id VARCHAR(6)) ya se
--   creó, está vacía: ejecutar antes  DROP TABLE parlevel_productos_map;
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS parlevel_productos_map (
    id                 INT NOT NULL AUTO_INCREMENT,
    kapp_id            INT NOT NULL                                   COMMENT 'ID de la KAPP (tenant): kapps_db.kapps.id = tx.elementos.id_kapp',
    producto_id        INT NOT NULL                                   COMMENT 'ID del producto en KAPPS: tx.elementos.id (id_module_cat = 3)',
    parlevel_nombre    VARCHAR(150) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci NOT NULL
                                                                      COMMENT 'Nombre del producto en PARLEVEL',
    estado             TINYINT(1) NOT NULL DEFAULT 1                  COMMENT '1 = activo, 0 = inactivo',
    id_usuario         INT NULL                                       COMMENT 'kapps_db.accounts.id de quien creó el mapeo',
    fecha_creacion     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    fecha_modificacion DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    UNIQUE KEY uq_parlevel_kapp_nombre (kapp_id, parlevel_nombre),
    KEY ix_parlevel_kapp_producto (kapp_id, producto_id),
    CONSTRAINT fk_parlevel_map_elemento FOREIGN KEY (producto_id) REFERENCES elementos (id) ON DELETE CASCADE
) ENGINE = InnoDB
  DEFAULT CHARSET = utf8mb4
  COMMENT = 'Mapeo de productos KAPPS <-> PARLEVEL por KAPP';


-- ---------------------------------------------------------------------
-- 2026-11-06  Contraseñas con hash (migración gradual)
--   Hasta ahora las contraseñas se guardaban con aes_encrypt (reversible).
--   La aplicación ahora valida con password_hash (pbkdf2-sha256). Si la cuenta aún
--   no tiene hash, valida con la clave antigua (password2) y, si es correcta,
--   guarda el hash en ese mismo ingreso. password2 NO se borra aquí porque
--   otras aplicaciones del ecosistema (tx) podrían seguir leyéndola.
--   La app funciona aunque esta columna aún no exista (usa solo password2).
-- ---------------------------------------------------------------------
-- Idempotente (2026-11-18: antes daba error 1060 si la columna ya existía, lo que
-- detenía el script completo al aplicarlo sobre una base que ya la tenía).
SET @acc_col := (SELECT COUNT(*) FROM information_schema.columns
                  WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND column_name = 'password_hash');
SET @acc_sql := IF(@acc_col = 0, 'ALTER TABLE kapps_db.accounts ADD COLUMN password_hash VARCHAR(255) NULL AFTER password2', 'SELECT 1');
PREPARE acc_stmt FROM @acc_sql;
EXECUTE acc_stmt;
DEALLOCATE PREPARE acc_stmt;

-- OPCIONAL, cuando TODOS los administradores (kapp_id = 0) ya tengan hash y
-- se confirme que ninguna otra aplicación lee su password2:
-- UPDATE kapps_db.accounts SET password2 = NULL WHERE kapp_id = 0 AND password_hash IS NOT NULL;


-- ---------------------------------------------------------------------
-- 2026-11-06  Límite de intentos de login en base de datos
--   Antes el contador vivía en memoria de cada proceso (no se compartía
--   entre workers). Ahora se guarda aquí: 5 fallos por IP+usuario o 20 por IP
--   en 5 minutos bloquean el ingreso temporalmente. Si la tabla no existe, la
--   app usa el contador en memoria.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS kapps_db.login_intentos (
    id      BIGINT NOT NULL AUTO_INCREMENT,
    ip      VARCHAR(45) NOT NULL,
    usuario VARCHAR(60) NOT NULL,
    fecha   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    KEY ix_login_intentos_ip_usuario_fecha (ip, usuario, fecha),
    KEY ix_login_intentos_fecha (fecha)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;


-- ---------------------------------------------------------------------
-- 2026-11-09  Parámetro por kapp: mostrar errores 500 en pantalla (TX)
--   Para diagnosticar a un solo cliente sin afectar a los demás. Apagado
--   por defecto. Se enciende y apaga en Admin > kapp > módulo
--   CONFIGURACION (la kapp debe tener ese módulo activo). TX lo lee por
--   nombre: no cambiar el nombre.
-- ---------------------------------------------------------------------
INSERT INTO kapps_db.tx_params_cat
    (module_id, nombre, descripcion, estado, html_type, category, customizable, required, `system`, default_value)
SELECT 6, 'Mostrar Errores en Pantalla', 'Muestra el detalle del error 500 (temporal)', 1, 'CHECKBOX', 'PARAMETERS', 1, 1, 1, '0'
FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.tx_params_cat WHERE module_id = 6 AND nombre = 'Mostrar Errores en Pantalla');


-- ---------------------------------------------------------------------
-- 2026-11-10  Módulo BARBERÍAS (administración multi-barbería y reservas)
--   Módulo nuevo de TX (código 'brb'). Se habilita por KAPP desde Admin
--   (Configuración de módulos), igual que los demás. La KAPP es la
--   organización: un propietario (cuenta nivel 1) administra todas sus
--   barberías; los demás roles se asignan en brb_roles o vinculando una
--   cuenta a un barbero (brb_barberos.cuenta_id).
--
--   Convenciones de estas tablas:
--     * Todas llevan prefijo brb_ y viven en el esquema de datos (tx).
--       Ejecutar esta sección con ese esquema seleccionado (USE tx; o USE tx_pre; en el sandbox).
--     * Fechas/horas de citas y bloqueos se guardan en UTC (columnas *_utc);
--       la app las muestra en la zona horaria de cada barbería.
--     * Horarios semanales: dia_semana 0 = lunes ... 6 = domingo.
--     * No toca ninguna tabla de los otros módulos.
--   Documentación: tx/docs/modules/barberias/
-- ---------------------------------------------------------------------
INSERT INTO kapps_db.kapps_modules_cat (type, name, description, active, code)
SELECT 'MAIN', 'BARBERIA', 'Administración de barberías y reservas de clientes', 1, 'brb'
FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.kapps_modules_cat WHERE code = 'brb');

CREATE TABLE IF NOT EXISTS brb_barberias (
    id                    INT NOT NULL AUTO_INCREMENT,
    kapp_id               INT NOT NULL COMMENT 'Organización dueña: kapps_db.kapps.id',
    nombre                VARCHAR(80) NOT NULL,
    slug                  VARCHAR(60) NOT NULL COMMENT 'URL pública: /reservar/<slug>',
    descripcion           VARCHAR(400) NULL,
    logo                  VARCHAR(120) NULL COMMENT 'Archivo en static/brb/uploads',
    direccion             VARCHAR(200) NULL,
    telefono              VARCHAR(20) NULL,
    correo                VARCHAR(100) NULL,
    zona_horaria          VARCHAR(40) NOT NULL DEFAULT 'America/Costa_Rica',
    activo                TINYINT(1) NOT NULL DEFAULT 1,
    multi_servicio        TINYINT(1) NOT NULL DEFAULT 1 COMMENT '1 = el cliente puede elegir varios servicios',
    requiere_aprobacion   TINYINT(1) NOT NULL DEFAULT 0 COMMENT '1 = las reservas nacen pendientes',
    intervalo_min         SMALLINT NOT NULL DEFAULT 15 COMMENT 'Cada cuántos minutos se ofrece un horario',
    buffer_min            SMALLINT NOT NULL DEFAULT 0 COMMENT 'Minutos libres entre citas',
    anticipacion_min      SMALLINT NOT NULL DEFAULT 60 COMMENT 'Minutos mínimos de anticipación para reservar',
    anticipacion_max_dias SMALLINT NOT NULL DEFAULT 30,
    limite_cambios_horas  SMALLINT NOT NULL DEFAULT 2 COMMENT 'Horas antes de la cita hasta las que el cliente puede cancelar o reprogramar',
    politica_cancelacion  VARCHAR(500) NULL,
    politica_menores      VARCHAR(15) NOT NULL DEFAULT 'responsable' COMMENT 'responsable | no | libre',
    edad_mayoria          TINYINT NOT NULL DEFAULT 18,
    telefono_obligatorio  TINYINT(1) NOT NULL DEFAULT 0,
    notif_email           TINYINT(1) NOT NULL DEFAULT 1,
    notif_sms             TINYINT(1) NOT NULL DEFAULT 0,
    recordatorio_horas    SMALLINT NOT NULL DEFAULT 24 COMMENT '0 = sin recordatorio',
    fecha_creacion        DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    UNIQUE KEY uq_brb_barberias_slug (slug),
    KEY ix_brb_barberias_kapp (kapp_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_barberos (
    id           INT NOT NULL AUTO_INCREMENT,
    kapp_id      INT NOT NULL,
    cuenta_id    INT NULL COMMENT 'kapps_db.accounts.id si el barbero ingresa a TX a ver su agenda',
    nombre       VARCHAR(80) NOT NULL,
    foto         VARCHAR(120) NULL,
    descripcion  VARCHAR(300) NULL,
    especialidad VARCHAR(80) NULL,
    telefono     VARCHAR(20) NULL,
    correo       VARCHAR(100) NULL,
    activo       TINYINT(1) NOT NULL DEFAULT 1,
    PRIMARY KEY (id),
    KEY ix_brb_barberos_kapp (kapp_id),
    KEY ix_brb_barberos_cuenta (cuenta_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_barbero_barberia (
    barbero_id  INT NOT NULL,
    barberia_id INT NOT NULL,
    PRIMARY KEY (barbero_id, barberia_id),
    KEY ix_brb_bb_barberia (barberia_id),
    CONSTRAINT fk_brb_bb_barbero FOREIGN KEY (barbero_id) REFERENCES brb_barberos (id) ON DELETE CASCADE,
    CONSTRAINT fk_brb_bb_barberia FOREIGN KEY (barberia_id) REFERENCES brb_barberias (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_servicios (
    id           INT NOT NULL AUTO_INCREMENT,
    barberia_id  INT NOT NULL,
    categoria    VARCHAR(60) NULL,
    nombre       VARCHAR(80) NOT NULL,
    descripcion  VARCHAR(300) NULL,
    precio       DECIMAL(10,2) NOT NULL DEFAULT 0,
    duracion_min SMALLINT NOT NULL,
    imagen       VARCHAR(120) NULL,
    activo       TINYINT(1) NOT NULL DEFAULT 1,
    orden        SMALLINT NOT NULL DEFAULT 0,
    PRIMARY KEY (id),
    KEY ix_brb_servicios_barberia (barberia_id),
    CONSTRAINT fk_brb_servicios_barberia FOREIGN KEY (barberia_id) REFERENCES brb_barberias (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_barbero_servicio (
    barbero_id   INT NOT NULL,
    servicio_id  INT NOT NULL,
    precio       DECIMAL(10,2) NULL COMMENT 'NULL = precio del servicio',
    duracion_min SMALLINT NULL COMMENT 'NULL = duración del servicio',
    PRIMARY KEY (barbero_id, servicio_id),
    KEY ix_brb_bs_servicio (servicio_id),
    CONSTRAINT fk_brb_bs_barbero FOREIGN KEY (barbero_id) REFERENCES brb_barberos (id) ON DELETE CASCADE,
    CONSTRAINT fk_brb_bs_servicio FOREIGN KEY (servicio_id) REFERENCES brb_servicios (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_horarios (
    id          INT NOT NULL AUTO_INCREMENT,
    barberia_id INT NOT NULL,
    barbero_id  INT NULL COMMENT 'NULL = horario de apertura de la barbería',
    tipo        VARCHAR(10) NOT NULL DEFAULT 'trabajo' COMMENT 'trabajo | descanso (descanso solo aplica a barberos)',
    dia_semana  TINYINT NOT NULL COMMENT '0 = lunes ... 6 = domingo',
    hora_inicio TIME NOT NULL,
    hora_fin    TIME NOT NULL,
    PRIMARY KEY (id),
    KEY ix_brb_horarios (barberia_id, barbero_id, dia_semana),
    CONSTRAINT fk_brb_horarios_barberia FOREIGN KEY (barberia_id) REFERENCES brb_barberias (id) ON DELETE CASCADE,
    CONSTRAINT fk_brb_horarios_barbero FOREIGN KEY (barbero_id) REFERENCES brb_barberos (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_bloqueos (
    id          INT NOT NULL AUTO_INCREMENT,
    kapp_id     INT NOT NULL,
    barberia_id INT NULL COMMENT 'Con barbero_id NULL: cierre de toda la barbería (feriado)',
    barbero_id  INT NULL COMMENT 'Con valor: tiempo no disponible del barbero (en todas sus barberías)',
    tipo        VARCHAR(12) NOT NULL DEFAULT 'bloqueo' COMMENT 'feriado | vacaciones | libre | bloqueo',
    estado      VARCHAR(12) NOT NULL DEFAULT 'aprobado' COMMENT 'aprobado | solicitado (solo aprobado afecta la disponibilidad)',
    inicio_utc  DATETIME NOT NULL,
    fin_utc     DATETIME NOT NULL,
    motivo      VARCHAR(200) NULL,
    creado_por  INT NULL COMMENT 'kapps_db.accounts.id',
    PRIMARY KEY (id),
    KEY ix_brb_bloqueos_barberia (barberia_id, inicio_utc),
    KEY ix_brb_bloqueos_barbero (barbero_id, inicio_utc),
    CONSTRAINT fk_brb_bloqueos_barberia FOREIGN KEY (barberia_id) REFERENCES brb_barberias (id) ON DELETE CASCADE,
    CONSTRAINT fk_brb_bloqueos_barbero FOREIGN KEY (barbero_id) REFERENCES brb_barberos (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_roles (
    id          INT NOT NULL AUTO_INCREMENT,
    cuenta_id   INT NOT NULL COMMENT 'kapps_db.accounts.id',
    barberia_id INT NOT NULL,
    rol         VARCHAR(10) NOT NULL DEFAULT 'admin' COMMENT 'admin = administrador de esa barbería',
    PRIMARY KEY (id),
    UNIQUE KEY uq_brb_roles (cuenta_id, barberia_id, rol),
    CONSTRAINT fk_brb_roles_barberia FOREIGN KEY (barberia_id) REFERENCES brb_barberias (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_clientes (
    id               INT NOT NULL AUTO_INCREMENT,
    kapp_id          INT NOT NULL,
    nombre           VARCHAR(80) NOT NULL,
    correo           VARCHAR(100) NULL,
    telefono         VARCHAR(20) NULL,
    google_sub       VARCHAR(64) NULL COMMENT 'Identificador estable de Google (claim sub)',
    acepta_marketing TINYINT(1) NOT NULL DEFAULT 0,
    notif_email      TINYINT(1) NOT NULL DEFAULT 1,
    notif_sms        TINYINT(1) NOT NULL DEFAULT 1,
    anonimizado      TINYINT(1) NOT NULL DEFAULT 0,
    fecha_creacion   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    UNIQUE KEY uq_brb_clientes_google (kapp_id, google_sub),
    KEY ix_brb_clientes_correo (kapp_id, correo),
    KEY ix_brb_clientes_telefono (kapp_id, telefono)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_citas (
    id                  INT NOT NULL AUTO_INCREMENT,
    kapp_id             INT NOT NULL,
    barberia_id         INT NOT NULL,
    barbero_id          INT NOT NULL,
    cliente_id          INT NOT NULL,
    codigo              VARCHAR(10) NOT NULL COMMENT 'Identificador que ve el cliente',
    token               CHAR(32) NOT NULL COMMENT 'Secreto del enlace para ver/cancelar la reserva',
    idem_key            CHAR(32) NULL COMMENT 'Evita duplicar la reserva si el formulario se envía dos veces',
    inicio_utc          DATETIME NOT NULL,
    fin_utc             DATETIME NOT NULL,
    duracion_min        SMALLINT NOT NULL,
    precio_total        DECIMAL(10,2) NOT NULL DEFAULT 0,
    estado              VARCHAR(12) NOT NULL DEFAULT 'confirmada' COMMENT 'pendiente | confirmada | completada | cancelada | ausente',
    origen              VARCHAR(8) NOT NULL DEFAULT 'web' COMMENT 'web | admin',
    es_menor            TINYINT(1) NOT NULL DEFAULT 0,
    nombre_menor        VARCHAR(80) NULL,
    notas               VARCHAR(300) NULL,
    fecha_creacion      DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    fecha_actualizacion DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_brb_citas_codigo (codigo),
    UNIQUE KEY uq_brb_citas_token (token),
    UNIQUE KEY uq_brb_citas_idem (idem_key),
    KEY ix_brb_citas_barbero (barbero_id, inicio_utc),
    KEY ix_brb_citas_barberia (barberia_id, inicio_utc),
    KEY ix_brb_citas_cliente (cliente_id),
    CONSTRAINT fk_brb_citas_barberia FOREIGN KEY (barberia_id) REFERENCES brb_barberias (id),
    CONSTRAINT fk_brb_citas_barbero FOREIGN KEY (barbero_id) REFERENCES brb_barberos (id),
    CONSTRAINT fk_brb_citas_cliente FOREIGN KEY (cliente_id) REFERENCES brb_clientes (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_cita_servicios (
    id           INT NOT NULL AUTO_INCREMENT,
    cita_id      INT NOT NULL,
    servicio_id  INT NULL,
    nombre       VARCHAR(80) NOT NULL COMMENT 'Copia al momento de reservar',
    precio       DECIMAL(10,2) NOT NULL,
    duracion_min SMALLINT NOT NULL,
    PRIMARY KEY (id),
    KEY ix_brb_cs_cita (cita_id),
    CONSTRAINT fk_brb_cs_cita FOREIGN KEY (cita_id) REFERENCES brb_citas (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_consentimientos (
    id         INT NOT NULL AUTO_INCREMENT,
    kapp_id    INT NOT NULL,
    cliente_id INT NOT NULL,
    cita_id    INT NULL,
    tipo       VARCHAR(20) NOT NULL COMMENT 'privacidad | terminos | marketing | mayoria_edad | responsable_menor',
    version    VARCHAR(20) NOT NULL COMMENT 'Versión del texto aceptado',
    aceptado   TINYINT(1) NOT NULL,
    ip         VARCHAR(45) NULL,
    fecha_utc  DATETIME NOT NULL,
    PRIMARY KEY (id),
    KEY ix_brb_consent_cliente (cliente_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_notificaciones (
    id            INT NOT NULL AUTO_INCREMENT,
    kapp_id       INT NOT NULL,
    cita_id       INT NOT NULL,
    canal         VARCHAR(6) NOT NULL COMMENT 'email | sms',
    tipo          VARCHAR(14) NOT NULL COMMENT 'confirmacion | recordatorio | modificacion | cancelacion',
    destino       VARCHAR(100) NOT NULL,
    estado        VARCHAR(10) NOT NULL DEFAULT 'pendiente' COMMENT 'pendiente | enviado | fallido',
    error         VARCHAR(300) NULL,
    intentos      TINYINT NOT NULL DEFAULT 0,
    fecha_utc     DATETIME NOT NULL,
    fecha_envio_utc DATETIME NULL,
    PRIMARY KEY (id),
    KEY ix_brb_notif_cita (cita_id),
    KEY ix_brb_notif_estado (kapp_id, estado)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_auditoria (
    id          INT NOT NULL AUTO_INCREMENT,
    kapp_id     INT NOT NULL,
    barberia_id INT NULL,
    cita_id     INT NULL,
    actor       VARCHAR(10) NOT NULL COMMENT 'cliente | staff | sistema',
    cuenta_id   INT NULL COMMENT 'kapps_db.accounts.id cuando actor = staff',
    accion      VARCHAR(30) NOT NULL,
    detalle     VARCHAR(400) NULL,
    fecha_utc   DATETIME NOT NULL,
    PRIMARY KEY (id),
    KEY ix_brb_auditoria_cita (cita_id),
    KEY ix_brb_auditoria_barberia (barberia_id, fecha_utc)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_solicitudes_datos (
    id            INT NOT NULL AUTO_INCREMENT,
    kapp_id       INT NOT NULL,
    cliente_id    INT NOT NULL,
    tipo          VARCHAR(14) NOT NULL COMMENT 'acceso | rectificacion | eliminacion',
    detalle       VARCHAR(400) NULL,
    estado        VARCHAR(10) NOT NULL DEFAULT 'pendiente' COMMENT 'pendiente | atendida',
    fecha_utc     DATETIME NOT NULL,
    atendida_por  INT NULL,
    fecha_atencion_utc DATETIME NULL,
    PRIMARY KEY (id),
    KEY ix_brb_solicitudes (kapp_id, estado)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;


-- ---------------------------------------------------------------------
-- 2026-11-10  Tabla inv_favoritos (productos favoritos de Tienda/Inventario)
--   El código la usa desde que existen los favoritos (crud_elementos.get_favoritos
--   y save_favoritos) pero nunca quedó en ningún script: en una base nueva la
--   Tienda fallaba con "Table inv_favoritos doesn't exist".
--   Guarda QUÉ productos son favoritos de cada KAPP y en qué orden.
--   No confundir con ctz_inv_favoritos, que guarda qué CAMPOS del producto se
--   muestran en el botón de cada favorito.
--   Ejecutar con el esquema de datos seleccionado (USE tx; o USE tx_pre; en el sandbox). Si la tabla ya
--   existe (producción), no hace nada.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS inv_favoritos (
    id          INT NOT NULL AUTO_INCREMENT,
    kapp_id     INT NOT NULL,
    screen_id   INT NOT NULL COMMENT 'ctz_module_screens.id (1 = PRODUCTO)',
    elemento_id INT NOT NULL COMMENT 'elementos.id del producto',
    ranking     INT NOT NULL COMMENT 'Posición en la lista: 1 = primero',
    PRIMARY KEY (id),
    UNIQUE KEY uq_inv_favoritos (kapp_id, screen_id, elemento_id),
    KEY ix_inv_favoritos_orden (kapp_id, screen_id, ranking)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;


-- ---------------------------------------------------------------------
-- 2026-11-10  Licencias de barberías por KAPP: parámetro de configuración (módulo BARBERIA)
--   Cuántas barberías ACTIVAS puede tener una KAPP. Es un dato comercial
--   (va ligado al precio): se configura en Admin, en la configuración de cada
--   KAPP (Parámetros > BARBERIA > LICENCIAS), igual que los demás parámetros.
--   El administrador de la KAPP en TX ve cuántas usa y no puede cambiarlas
--   (TX no escribe en tx_params).
--   Reglas: solo cuentan las barberías activas (brb_barberias.activo = 1).
--   Una KAPP que ya está por encima del límite no pierde nada: sigue
--   operando, pero no puede crear ni activar más.
--   Valor inicial 1 (default_value). El parámetro solo aparece en Admin para
--   las KAPPs que tienen activo el módulo BARBERIA.
--   TX lo busca por módulo + categoría 'LICENCIAS': no cambiar la categoría.
--   Idempotente. Una versión anterior de este cambio usaba una columna en
--   kapps_db.kapps; se descartó. Si esa columna llegó a crearse (todas las KAPP
--   con su valor inicial 1), el último paso la elimina.
-- ---------------------------------------------------------------------
INSERT INTO kapps_db.tx_params_cat
    (module_id, nombre, descripcion, estado, html_type, html_additional, category, customizable, required, `system`, default_value)
SELECT c.id, 'Licencias de Barberías', 'Barberías activas permitidas', 1, 'number', 'min=0 max=999 step=1', 'LICENCIAS', 1, 1, 1, '1'
FROM kapps_db.kapps_modules_cat c
WHERE c.code = 'brb'
  AND NOT EXISTS (SELECT 1 FROM kapps_db.tx_params_cat p WHERE p.module_id = c.id AND p.category = 'LICENCIAS');

SET @brb_col := (SELECT COUNT(*) FROM information_schema.columns
                  WHERE table_schema = 'kapps_db' AND table_name = 'kapps' AND column_name = 'licencias_barberias');
SET @brb_sql := IF(@brb_col = 1, 'ALTER TABLE kapps_db.kapps DROP COLUMN licencias_barberias', 'SELECT 1');
PREPARE brb_stmt FROM @brb_sql;
EXECUTE brb_stmt;
DEALLOCATE PREPARE brb_stmt;


-- ---------------------------------------------------------------------
-- 2026-11-11  PARLEVEL: mapeo de máquinas y tabla de la carga del Prekitting (módulo DESPACHO)
--   Estas dos tablas ya se usan en el código (mod_dispatch.parlevel_guardar) y están
--   definidas en kappsDB/cambios_a_prod.sql, pero no en este archivo: una base nueva
--   no las tenía y la carga del Prekitting fallaba. Aquí se crean de forma idempotente
--   (si ya existen en producción no se toca nada).
--
--   parlevel_maquinas_map: a qué máquina de KAPPS (tx.clientes, id_module_cat = 5)
--     corresponde cada nombre de máquina de PARLEVEL.
--     Mapeo 1 a 1: un nombre de PARLEVEL por máquina y una máquina por nombre
--     (UNIQUE id_kapp + parlevel_machine, y UNIQUE id_kapp + id_cliente).
--   parlevel_productos_map (ver sección 2026-11-06): desde esta versión TX también lo
--     escribe y mantiene 1 a 1 (un nombre por producto) en la aplicación; la tabla
--     no cambia (puede haber alias viejos creados desde Admin: TX los reemplaza al
--     guardar el producto).
--   parlevel_productos_prekiting: filas de cada archivo Prekitting cargado.
--
--   La integración se activa por KAPP con el parámetro "Integración con PARLEVEL"
--   (módulo DESPACHO, ya existente). Sin él TX no muestra nada de esto.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS parlevel_maquinas_map (
    id               INT NOT NULL AUTO_INCREMENT,
    id_kapp          INT NOT NULL                                   COMMENT 'ID de la KAPP (tenant)',
    parlevel_machine VARCHAR(100) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci NOT NULL
                                                                    COMMENT 'Nombre de la máquina en PARLEVEL',
    id_cliente       INT NOT NULL                                   COMMENT 'ID de la máquina en KAPPS: tx.clientes.id (id_module_cat = 5)',
    PRIMARY KEY (id),
    UNIQUE KEY uq_kapp_machine (id_kapp, parlevel_machine),
    UNIQUE KEY uq_kapp_cliente (id_kapp, id_cliente)
) ENGINE = InnoDB
  DEFAULT CHARSET = utf8mb4
  COMMENT = 'Mapeo de máquinas KAPPS <-> PARLEVEL por KAPP';

CREATE TABLE IF NOT EXISTS parlevel_productos_prekiting (
    id                    INT NOT NULL AUTO_INCREMENT,
    id_carga              CHAR(36) NOT NULL,
    id_kapp               INT NOT NULL,
    id_usuario            INT NOT NULL,
    nombre_archivo        VARCHAR(255) NULL,
    fecha_proceso         DATETIME NULL DEFAULT CURRENT_TIMESTAMP,
    daily_route           VARCHAR(20) NULL,
    planned_for           DATE NULL,
    route                 VARCHAR(100) NULL,
    location              VARCHAR(150) NULL,
    asset                 VARCHAR(50) NULL,
    machine               VARCHAR(100) NULL,
    transaccion           VARCHAR(20) NULL,
    prekit_alias          VARCHAR(20) NULL,
    cst_id                VARCHAR(20) NULL,
    product               VARCHAR(200) NULL,
    price                 DECIMAL(12,4) NULL,
    prekit_quantity       INT NULL,
    parlevel              INT NULL,
    filler_username       VARCHAR(100) NULL,
    delivery_sequence     INT NULL,
    id_producto           INT NULL,
    existencia            INT NULL,
    requerido_total       INT NULL,
    estado_disponibilidad VARCHAR(20) NULL,
    id_cliente            INT NULL,
    PRIMARY KEY (id),
    KEY ix_carga (id_carga),
    KEY ix_kapp_fecha (id_kapp, planned_for, daily_route)
) ENGINE = InnoDB
  DEFAULT CHARSET = utf8mb4
  COMMENT = 'Filas de cada archivo Prekitting de PARLEVEL cargado';


-- ---------------------------------------------------------------------
-- 2026-11-18  PARLEVEL: despacho de una carga del Prekitting (módulo DESPACHO)
--   «Continuar con el despacho» crea un despacho (tnd_ventas, id_modulo 5) por
--   máquina con todos sus productos, en una sola transacción: o se despachan
--   todas las máquinas y productos, o ninguno. Estas columnas guardan qué carga
--   se despachó, con qué despacho cada máquina, cuándo y quién; impiden
--   despachar dos veces la misma carga o la misma ruta y fecha.
--   El índice acelera la búsqueda de cargas ya despachadas por ruta y fecha.
--   Idempotente (cada columna/índice solo se crea si no existe).
-- ---------------------------------------------------------------------
SET @pl_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'parlevel_productos_prekiting' AND column_name = 'id_venta');
SET @pl_sql := IF(@pl_col = 0, 'ALTER TABLE parlevel_productos_prekiting ADD COLUMN id_venta INT NULL COMMENT ''tnd_ventas.id del despacho de esta máquina''', 'SELECT 1');
PREPARE pl_stmt FROM @pl_sql;
EXECUTE pl_stmt;
DEALLOCATE PREPARE pl_stmt;

SET @pl_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'parlevel_productos_prekiting' AND column_name = 'fecha_despacho');
SET @pl_sql := IF(@pl_col = 0, 'ALTER TABLE parlevel_productos_prekiting ADD COLUMN fecha_despacho DATETIME NULL COMMENT ''Cuándo se despachó la carga (NULL = sin despachar)''', 'SELECT 1');
PREPARE pl_stmt FROM @pl_sql;
EXECUTE pl_stmt;
DEALLOCATE PREPARE pl_stmt;

SET @pl_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'parlevel_productos_prekiting' AND column_name = 'id_usuario_despacho');
SET @pl_sql := IF(@pl_col = 0, 'ALTER TABLE parlevel_productos_prekiting ADD COLUMN id_usuario_despacho INT NULL COMMENT ''kapps_db.accounts.id de quien despachó''', 'SELECT 1');
PREPARE pl_stmt FROM @pl_sql;
EXECUTE pl_stmt;
DEALLOCATE PREPARE pl_stmt;

SET @pl_idx := (SELECT COUNT(*) FROM information_schema.statistics
                 WHERE table_schema = DATABASE() AND table_name = 'parlevel_productos_prekiting' AND index_name = 'ix_kapp_despacho');
SET @pl_sql := IF(@pl_idx = 0, 'ALTER TABLE parlevel_productos_prekiting ADD KEY ix_kapp_despacho (id_kapp, daily_route, planned_for, fecha_despacho)', 'SELECT 1');
PREPARE pl_stmt FROM @pl_sql;
EXECUTE pl_stmt;
DEALLOCATE PREPARE pl_stmt;

-- ---------------------------------------------------------------------
-- 2026-11-19  Ingreso a TX con Google ("Continuar con Google")
--   Parámetro por kapp 'Login con Google' (módulo 6 CONFIGURACION,
--   apagado por defecto): se enciende en Admin > kapp > CONFIGURACION o
--   en TX > Usuarios (administrador nivel 1). TX lo lee por nombre: no
--   cambiar el nombre.
--   accounts.google_login: el usuario puede entrar con Google (1 = sí).
--   accounts.google_sub: cuenta de Google vinculada (claim sub). Se llena
--   en el primer ingreso, buscando por el correo del usuario; se borra al
--   cambiar el correo o al quitarle el permiso.
--   Idempotente.
-- ---------------------------------------------------------------------
INSERT INTO kapps_db.tx_params_cat
    (module_id, nombre, descripcion, estado, html_type, category, customizable, required, `system`, default_value)
SELECT 6, 'Login con Google', 'Permite ingresar con una cuenta de Google', 1, 'CHECKBOX', 'PARAMETERS', 1, 1, 1, '0'
FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.tx_params_cat WHERE module_id = 6 AND nombre = 'Login con Google');

SET @gl_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND column_name = 'google_login');
SET @gl_sql := IF(@gl_col = 0, 'ALTER TABLE kapps_db.accounts ADD COLUMN google_login TINYINT(1) NOT NULL DEFAULT 1 COMMENT ''Puede ingresar con Google (si la kapp lo permite)''', 'SELECT 1');
PREPARE gl_stmt FROM @gl_sql;
EXECUTE gl_stmt;
DEALLOCATE PREPARE gl_stmt;

SET @gl_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND column_name = 'google_sub');
SET @gl_sql := IF(@gl_col = 0, 'ALTER TABLE kapps_db.accounts ADD COLUMN google_sub VARCHAR(64) NULL COMMENT ''Cuenta de Google vinculada (claim sub)''', 'SELECT 1');
PREPARE gl_stmt FROM @gl_sql;
EXECUTE gl_stmt;
DEALLOCATE PREPARE gl_stmt;

SET @gl_idx := (SELECT COUNT(*) FROM information_schema.statistics
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND index_name = 'uq_accounts_google');
SET @gl_sql := IF(@gl_idx = 0, 'ALTER TABLE kapps_db.accounts ADD UNIQUE KEY uq_accounts_google (kapp_id, google_sub)', 'SELECT 1');
PREPARE gl_stmt FROM @gl_sql;
EXECUTE gl_stmt;
DEALLOCATE PREPARE gl_stmt;


-- ---------------------------------------------------------------------
-- 2026-11-19  Procedimiento reportes_data_temporal sin esquema fijo
--   La versión anterior leía de tx.elementos_datos, tx.ctz y tx.inv_lotes_log
--   con el esquema escrito: en el sandbox (tx_pre) el reporte de existencias
--   de Inventario tomaba datos de PRODUCCIÓN. Esta versión usa las tablas de
--   la base donde se crea el procedimiento.
--   Ejecutar UNA VEZ EN CADA BASE de datos: con USE tx; y con USE tx_pre;
--   (en phpMyAdmin: elegir la base y usar el delimitador $$).
--   Idempotente (DROP + CREATE).
-- ---------------------------------------------------------------------
DROP PROCEDURE IF EXISTS reportes_data_temporal;
DELIMITER $$
CREATE PROCEDURE reportes_data_temporal (IN par_kapp_id INT, IN par_reporte_id INT, IN fecha_inicio DATE, IN fecha_fin DATE)
BEGIN
    delete from reportes_data_temporal where kapp_id=par_kapp_id AND reporte_id=par_reporte_id;

    insert into reportes_data_temporal (kapp_id, reporte_id, valor1, valor2)
    select par_kapp_id, par_reporte_id, ed.valor, ed3.valor
        from elementos_datos ed
            left join elementos_datos ed2 on ed2.id_elemento = ed.id_elemento and ed2.id_ctz = (select id from ctz where id_kapp=par_kapp_id and id_ctz_base=14)
            left join elementos_datos ed3 on ed3.id_elemento = ed.id_elemento and ed3.id_ctz = (select id from ctz where id_kapp=par_kapp_id and id_ctz_base=19)
        where ed.id_ctz = (select id from ctz where id_kapp=par_kapp_id and id_ctz_base=3) and ed2.valor>0
        group by ed.valor, ed3.valor
    union
    select par_kapp_id, par_reporte_id, ed2.valor id_producto, ed4.valor
        from elementos e
            inner join elementos_datos ed on ed.id_elemento=e.id and ed.id_ctz = (select id from ctz where id_kapp = par_kapp_id and id_ctz_base=6)
            inner join elementos_datos ed2 on ed2.id_elemento=e.id and ed2.id_ctz = (select id from ctz where id_kapp = par_kapp_id and id_ctz_base=3)
            inner join elementos_datos ed4 on ed4.id_elemento=e.id and ed4.id_ctz = (select id from ctz where id_kapp = par_kapp_id and id_ctz_base=19)
        where id_kapp = par_kapp_id and ed.valor between fecha_inicio and fecha_fin
        group by ed2.valor, ed4.valor
    union
    select par_kapp_id, par_reporte_id, id_producto, edx.valor
        from inv_lotes_log ll
            left join elementos_datos edx on edx.id_elemento=ll.id_lote
                and edx.id_ctz = (SELECT id FROM ctz where id_kapp=par_kapp_id and id_ctz_base=19)
        where fecha between fecha_inicio and fecha_fin and tipo=5
        group by id_producto, edx.valor;

    COMMIT;
END$$
DELIMITER ;


-- ---------------------------------------------------------------------
-- 2026-11-19  Perfil de usuario: edad, privacidad, tema y foto
--   accounts.fecha_nacimiento: la registra CADA usuario al entrar; menores
--     de 18 años no ingresan (TX y Admin).
--   accounts.politica_version / politica_fecha: versión de la política de
--     privacidad (Ley 8968) que el usuario aceptó y cuándo. Si TX publica una
--     versión nueva, se le pide aceptarla de nuevo.
--   accounts.tema: tema de color elegido (bosque, arrecife, manglar, volcan,
--     paramo). NULL = bosque.
--   accounts_foto: foto de perfil reducida en el navegador (máx. 200 KB).
--   Esquema kapps_db (compartido por producción y sandbox). Idempotente.
-- ---------------------------------------------------------------------
SET @pf_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND column_name = 'fecha_nacimiento');
SET @pf_sql := IF(@pf_col = 0, 'ALTER TABLE kapps_db.accounts ADD COLUMN fecha_nacimiento DATE NULL COMMENT ''La registra el propio usuario; menores de 18 no ingresan''', 'SELECT 1');
PREPARE pf_stmt FROM @pf_sql;
EXECUTE pf_stmt;
DEALLOCATE PREPARE pf_stmt;

SET @pf_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND column_name = 'politica_version');
SET @pf_sql := IF(@pf_col = 0, 'ALTER TABLE kapps_db.accounts ADD COLUMN politica_version VARCHAR(20) NULL COMMENT ''Versión de la política de privacidad aceptada''', 'SELECT 1');
PREPARE pf_stmt FROM @pf_sql;
EXECUTE pf_stmt;
DEALLOCATE PREPARE pf_stmt;

SET @pf_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND column_name = 'politica_fecha');
SET @pf_sql := IF(@pf_col = 0, 'ALTER TABLE kapps_db.accounts ADD COLUMN politica_fecha DATETIME NULL COMMENT ''Cuándo aceptó la política''', 'SELECT 1');
PREPARE pf_stmt FROM @pf_sql;
EXECUTE pf_stmt;
DEALLOCATE PREPARE pf_stmt;

SET @pf_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND column_name = 'tema');
SET @pf_sql := IF(@pf_col = 0, 'ALTER TABLE kapps_db.accounts ADD COLUMN tema VARCHAR(20) NULL COMMENT ''Tema de color de la interfaz''', 'SELECT 1');
PREPARE pf_stmt FROM @pf_sql;
EXECUTE pf_stmt;
DEALLOCATE PREPARE pf_stmt;

CREATE TABLE IF NOT EXISTS kapps_db.accounts_foto (
    id_account   INT          NOT NULL PRIMARY KEY COMMENT 'kapps_db.accounts.id',
    mime         VARCHAR(20)  NOT NULL                COMMENT 'image/jpeg, image/png o image/webp',
    datos        MEDIUMBLOB   NOT NULL                COMMENT 'Imagen reducida (máx. 200 KB)',
    actualizado  DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COMMENT = 'Foto de perfil de cada usuario';


-- ---------------------------------------------------------------------
-- 2026-11-20  Ingreso con Google sin código de negocio
--   Una cuenta de Google identifica a UN solo usuario de KAPPS: TX busca el
--   negocio por google_sub (o, la primera vez, por el correo). Al guardar un
--   usuario con "Puede entrar con Google", TX y Admin rechazan un correo que
--   otro usuario ya tenga con Google. Aquí: google_sub único en toda la base.
--   Si dos usuarios quedaron vinculados a la misma cuenta de Google, se
--   conserva el vínculo del más antiguo (el otro se vuelve a vincular al
--   entrar, si corresponde). Idempotente.
-- ---------------------------------------------------------------------
UPDATE kapps_db.accounts a
  JOIN (SELECT google_sub, MIN(id) conservar FROM kapps_db.accounts
         WHERE google_sub IS NOT NULL GROUP BY google_sub HAVING COUNT(*) > 1) d
    ON d.google_sub = a.google_sub AND a.id <> d.conservar
   SET a.google_sub = NULL;

SET @gs_idx := (SELECT COUNT(*) FROM information_schema.statistics
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND index_name = 'uq_accounts_google_sub');
SET @gs_sql := IF(@gs_idx = 0, 'ALTER TABLE kapps_db.accounts ADD UNIQUE KEY uq_accounts_google_sub (google_sub)', 'SELECT 1');
PREPARE gs_stmt FROM @gs_sql;
EXECUTE gs_stmt;
DEALLOCATE PREPARE gs_stmt;


-- ---------------------------------------------------------------------
-- 2026-11-23  BARBERÍAS: Caja (cobros, ticket, devoluciones), encuestas de
--   satisfacción, clientes recurrentes y máximo de reservas configurable.
--   SOLO AGREGA: 6 tablas nuevas brb_* y 14 columnas nuevas en brb_barberias
--   (todas con valor por defecto o NULL; el código escribe esa tabla siempre
--   con lista de columnas). No modifica ni borra datos existentes y no toca
--   tablas de otros módulos ni de kapps_db.
--   El rol de caja se guarda en brb_roles con rol = 'caja' (sin cambio de
--   estructura; las consultas existentes filtran rol = 'admin').
--   Ejecutar con el esquema de datos seleccionado (USE tx; o USE tx_pre;).
--   Idempotente. Orden en producción: correr este SQL y DESPUÉS desplegar TX.
--   Documentación: tx/docs/modules/barberias/README.md (sección Caja).
-- ---------------------------------------------------------------------
SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'max_citas_cliente');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN max_citas_cliente TINYINT NOT NULL DEFAULT 2 COMMENT ''Reservas vigentes que un cliente puede tener a la vez (en toda la organización)''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_nombre_comercial');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_nombre_comercial VARCHAR(80) NULL COMMENT ''Ticket: nombre comercial (vacío = nombre de la barbería)''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_razon_social');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_razon_social VARCHAR(120) NULL COMMENT ''Ticket: nombre o razón social del contribuyente''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_tipo_cedula');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_tipo_cedula VARCHAR(10) NULL COMMENT ''Ticket: fisica | juridica | dimex | nite''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_cedula');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_cedula VARCHAR(20) NULL COMMENT ''Ticket: número de identificación del contribuyente''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_regimen');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_regimen VARCHAR(12) NOT NULL DEFAULT ''tradicional'' COMMENT ''tradicional | simplificado''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_iva_pct');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_iva_pct DECIMAL(5,2) NOT NULL DEFAULT 13.00 COMMENT ''Tarifa de IVA de los servicios''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_precios_con_iva');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_precios_con_iva TINYINT(1) NOT NULL DEFAULT 1 COMMENT ''1 = los precios ya incluyen el IVA''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_direccion');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_direccion VARCHAR(200) NULL COMMENT ''Ticket: dirección (vacío = la de la barbería)''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_telefono');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_telefono VARCHAR(20) NULL COMMENT ''Ticket: teléfono (vacío = el de la barbería)''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_correo');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_correo VARCHAR(100) NULL COMMENT ''Ticket: correo (vacío = el de la barbería)''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_mostrar_cliente');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_mostrar_cliente TINYINT(1) NOT NULL DEFAULT 1 COMMENT ''1 = el ticket muestra el nombre del cliente si se conoce''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'tk_leyenda');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN tk_leyenda VARCHAR(300) NULL COMMENT ''Ticket: mensaje adicional al pie''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

SET @cj_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_barberias' AND column_name = 'encuesta_activa');
SET @cj_sql := IF(@cj_col = 0, 'ALTER TABLE brb_barberias ADD COLUMN encuesta_activa TINYINT(1) NOT NULL DEFAULT 0 COMMENT ''1 = enviar encuesta de satisfacción por correo después de cada cobro''', 'SELECT 1');
PREPARE cj_stmt FROM @cj_sql;
EXECUTE cj_stmt;
DEALLOCATE PREPARE cj_stmt;

CREATE TABLE IF NOT EXISTS brb_cobros (
    id              INT NOT NULL AUTO_INCREMENT,
    kapp_id         INT NOT NULL,
    barberia_id     INT NOT NULL,
    consecutivo     INT NOT NULL COMMENT 'Número del ticket, consecutivo por barbería',
    cita_id         INT NULL COMMENT 'Reserva que se cobra (NULL = cliente sin reserva)',
    cliente_id      INT NULL,
    cliente_nombre  VARCHAR(80) NULL,
    cliente_correo  VARCHAR(100) NULL,
    barbero_id      INT NULL COMMENT 'Quién atendió',
    forma_pago      VARCHAR(14) NOT NULL COMMENT 'efectivo | sinpe | tarjeta | transferencia',
    referencia      VARCHAR(60) NULL COMMENT 'Comprobante SINPE, transferencia o voucher',
    monto_recibido  DECIMAL(10,2) NULL COMMENT 'Efectivo entregado por el cliente',
    subtotal        DECIMAL(10,2) NOT NULL COMMENT 'Sin IVA, después del descuento',
    descuento       DECIMAL(10,2) NOT NULL DEFAULT 0,
    iva             DECIMAL(10,2) NOT NULL DEFAULT 0,
    total           DECIMAL(10,2) NOT NULL,
    iva_pct         DECIMAL(5,2) NOT NULL DEFAULT 0,
    emisor          TEXT NULL COMMENT 'JSON: datos del ticket al momento del cobro (razón social, cédula, régimen...)',
    notas           VARCHAR(200) NULL,
    idem_key        CHAR(32) NULL COMMENT 'Evita duplicar el cobro si el formulario se envía dos veces',
    cuenta_id       INT NOT NULL COMMENT 'kapps_db.accounts.id de quien cobró',
    fecha_utc       DATETIME NOT NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_brb_cobros_consecutivo (barberia_id, consecutivo),
    UNIQUE KEY uq_brb_cobros_idem (idem_key),
    KEY ix_brb_cobros_fecha (barberia_id, fecha_utc),
    KEY ix_brb_cobros_cita (cita_id),
    KEY ix_brb_cobros_barbero (barbero_id, fecha_utc),
    CONSTRAINT fk_brb_cobros_barberia FOREIGN KEY (barberia_id) REFERENCES brb_barberias (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_cobro_lineas (
    id              INT NOT NULL AUTO_INCREMENT,
    cobro_id        INT NOT NULL,
    servicio_id     INT NULL,
    descripcion     VARCHAR(120) NOT NULL,
    cantidad        SMALLINT NOT NULL DEFAULT 1,
    precio_unitario DECIMAL(10,2) NOT NULL COMMENT 'Como se cobra (con IVA si la barbería tiene precios con IVA)',
    total           DECIMAL(10,2) NOT NULL,
    PRIMARY KEY (id),
    KEY ix_brb_cl_cobro (cobro_id),
    CONSTRAINT fk_brb_cl_cobro FOREIGN KEY (cobro_id) REFERENCES brb_cobros (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_devoluciones (
    id                 INT NOT NULL AUTO_INCREMENT,
    kapp_id            INT NOT NULL,
    barberia_id        INT NOT NULL,
    cobro_id           INT NOT NULL,
    monto              DECIMAL(10,2) NOT NULL,
    forma_pago         VARCHAR(14) NOT NULL COMMENT 'Cómo se devolvió el dinero',
    justificacion      VARCHAR(400) NOT NULL,
    cuenta_id          INT NOT NULL COMMENT 'Quién hizo la devolución',
    fecha_utc          DATETIME NOT NULL,
    estado             VARCHAR(10) NOT NULL DEFAULT 'pendiente' COMMENT 'pendiente | revisada',
    revisada_por       INT NULL,
    fecha_revision_utc DATETIME NULL,
    nota_revision      VARCHAR(300) NULL,
    aviso_estado       VARCHAR(12) NULL COMMENT 'Correo al administrador: enviado | fallido | sin_destino',
    aviso_error        VARCHAR(300) NULL,
    PRIMARY KEY (id),
    KEY ix_brb_dev_cobro (cobro_id),
    KEY ix_brb_dev_barberia (barberia_id, estado, fecha_utc),
    CONSTRAINT fk_brb_dev_cobro FOREIGN KEY (cobro_id) REFERENCES brb_cobros (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_encuestas (
    id                  INT NOT NULL AUTO_INCREMENT,
    kapp_id             INT NOT NULL,
    barberia_id         INT NOT NULL,
    cobro_id            INT NOT NULL,
    cliente_id          INT NULL,
    correo              VARCHAR(100) NOT NULL,
    token               CHAR(32) NOT NULL COMMENT 'Secreto del enlace de la encuesta',
    barbero_id          INT NULL COMMENT 'Barbero que atendió según el cobro (el que aparece elegido)',
    barbero_calificado  INT NULL COMMENT 'Barbero que el cliente calificó',
    estrellas           TINYINT NULL COMMENT '1 a 5; NULL = sin responder',
    comentario          VARCHAR(500) NULL,
    envio_estado        VARCHAR(10) NOT NULL DEFAULT 'pendiente' COMMENT 'pendiente | enviado | fallido',
    envio_error         VARCHAR(300) NULL,
    intentos            TINYINT NOT NULL DEFAULT 0,
    fecha_utc           DATETIME NOT NULL,
    fecha_envio_utc     DATETIME NULL,
    fecha_respuesta_utc DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_brb_encuestas_token (token),
    UNIQUE KEY uq_brb_encuestas_cobro (cobro_id),
    KEY ix_brb_encuestas_barbero (barbero_calificado, fecha_respuesta_utc),
    CONSTRAINT fk_brb_encuestas_cobro FOREIGN KEY (cobro_id) REFERENCES brb_cobros (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_recurrentes (
    id             INT NOT NULL AUTO_INCREMENT,
    kapp_id        INT NOT NULL,
    barberia_id    INT NOT NULL,
    cliente_id     INT NOT NULL,
    con_espacio    TINYINT(1) NOT NULL DEFAULT 1 COMMENT '1 = tiene un espacio fijo reservado',
    barbero_id     INT NULL,
    servicio_id    INT NULL,
    dia_semana     TINYINT NULL COMMENT '0 = lunes ... 6 = domingo',
    hora           TIME NULL,
    frecuencia     VARCHAR(10) NULL COMMENT 'semanal | quincenal',
    fecha_inicio   DATE NOT NULL COMMENT 'Fecha en que se agregó: desde ahí se cuentan las semanas',
    activo         TINYINT(1) NOT NULL DEFAULT 1,
    notas          VARCHAR(200) NULL,
    creado_por     INT NULL,
    fecha_creacion DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    generado_hasta DATE NULL COMMENT 'Último día hasta el que ya se crearon las citas',
    PRIMARY KEY (id),
    KEY ix_brb_rec_barberia (barberia_id, activo),
    KEY ix_brb_rec_cliente (cliente_id),
    CONSTRAINT fk_brb_rec_barberia FOREIGN KEY (barberia_id) REFERENCES brb_barberias (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_recurrente_citas (
    recurrente_id INT NOT NULL,
    fecha         DATE NOT NULL,
    cita_id       INT NULL COMMENT 'NULL = no se pudo reservar ese día (ver motivo)',
    motivo        VARCHAR(200) NULL,
    PRIMARY KEY (recurrente_id, fecha),
    KEY ix_brb_rc_cita (cita_id),
    CONSTRAINT fk_brb_rc_recurrente FOREIGN KEY (recurrente_id) REFERENCES brb_recurrentes (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;


-- ---------------------------------------------------------------------
-- 2026-11-23  BARBERÍAS: la Caja es una función ADICIONAL que se activa
--   por KAPP desde Admin (Parámetros > BARBERIA > CAJA > "Caja de
--   Barberías"). Apagada por defecto: las KAPP que ya usan Barberías no
--   ven ningún cambio hasta que se les active.
--   SOLO AGREGA una fila al catálogo kapps_db.tx_params_cat (módulo
--   BARBERIA). No cambia estructuras ni datos. TX solo lo lee (busca por
--   módulo + categoría 'CAJA': no cambiar la categoría).
--   Idempotente.
-- ---------------------------------------------------------------------
INSERT INTO kapps_db.tx_params_cat
    (module_id, nombre, descripcion, estado, html_type, category, customizable, required, `system`, default_value)
SELECT c.id, 'Caja de Barberías', 'Cobros, ticket, devoluciones y encuesta', 1, 'CHECKBOX', 'CAJA', 1, 1, 1, '0'
FROM kapps_db.kapps_modules_cat c
WHERE c.code = 'brb'
  AND NOT EXISTS (SELECT 1 FROM kapps_db.tx_params_cat p WHERE p.module_id = c.id AND p.category = 'CAJA');


-- ---------------------------------------------------------------------
-- 2026-11-24  BARBERÍAS: Resumen personalizable por usuario.
--   SOLO AGREGA la tabla brb_preferencias (orden y bloques visibles del
--   Resumen de cada usuario, en JSON). No modifica tablas existentes ni
--   datos, y no toca otros módulos. Si falta, TX usa el orden de fábrica.
--   Ejecutar con el esquema de datos seleccionado (USE tx; o USE tx_pre;).
--   Idempotente.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS brb_preferencias (
    cuenta_id       INT NOT NULL COMMENT 'kapps_db.accounts.id',
    clave           VARCHAR(40) NOT NULL COMMENT 'inicio = orden del Resumen',
    valor           TEXT NOT NULL COMMENT 'JSON',
    actualizado_utc DATETIME NOT NULL,
    PRIMARY KEY (cuenta_id, clave)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;


-- ---------------------------------------------------------------------
-- 2026-11-24  BARBERÍAS: Pendientes de pago (el cliente paga después).
--   SOLO AGREGA 2 tablas nuevas brb_*. No modifica tablas existentes ni
--   datos, y no toca otros módulos ni kapps_db.
--   Un pendiente guarda los servicios y precios del día en que se atendió.
--   No es ingreso: el ingreso nace cuando se paga (se crea un cobro normal
--   en brb_cobros, con su ticket, y el pendiente queda 'pagado' con su
--   cobro_id). 'regalia' = el negocio decidió no cobrarlo (con motivo).
--   Ejecutar con el esquema de datos seleccionado (USE tx; o USE tx_pre;).
--   Idempotente.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS brb_pendientes (
    id                INT NOT NULL AUTO_INCREMENT,
    kapp_id           INT NOT NULL,
    barberia_id       INT NOT NULL,
    cliente_id        INT NOT NULL COMMENT 'Obligatorio: quién debe',
    barbero_id        INT NULL COMMENT 'Quién atendió',
    subtotal          DECIMAL(10,2) NOT NULL,
    descuento         DECIMAL(10,2) NOT NULL DEFAULT 0,
    iva               DECIMAL(10,2) NOT NULL DEFAULT 0,
    total             DECIMAL(10,2) NOT NULL,
    iva_pct           DECIMAL(5,2) NOT NULL DEFAULT 0,
    notas             VARCHAR(200) NULL,
    estado            VARCHAR(10) NOT NULL DEFAULT 'pendiente' COMMENT 'pendiente | pagado | regalia',
    cobro_id          INT NULL COMMENT 'brb_cobros.id con el que se pagó',
    motivo_regalia    VARCHAR(300) NULL,
    cerrado_por       INT NULL COMMENT 'kapps_db.accounts.id de quien lo cobró o lo dio en regalía',
    fecha_cierre_utc  DATETIME NULL,
    idem_key          CHAR(32) NULL COMMENT 'Evita duplicar si el formulario se envía dos veces',
    cuenta_id         INT NOT NULL COMMENT 'kapps_db.accounts.id de quien lo registró',
    fecha_utc         DATETIME NOT NULL COMMENT 'Cuándo se atendió y quedó pendiente',
    PRIMARY KEY (id),
    UNIQUE KEY uq_brb_pendientes_idem (idem_key),
    KEY ix_brb_pendientes_barberia (barberia_id, estado, fecha_utc),
    KEY ix_brb_pendientes_cliente (cliente_id, estado),
    KEY ix_brb_pendientes_cobro (cobro_id),
    CONSTRAINT fk_brb_pendientes_barberia FOREIGN KEY (barberia_id) REFERENCES brb_barberias (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_pendiente_lineas (
    id              INT NOT NULL AUTO_INCREMENT,
    pendiente_id    INT NOT NULL,
    servicio_id     INT NULL,
    descripcion     VARCHAR(120) NOT NULL,
    cantidad        SMALLINT NOT NULL DEFAULT 1,
    precio_unitario DECIMAL(10,2) NOT NULL,
    total           DECIMAL(10,2) NOT NULL,
    PRIMARY KEY (id),
    KEY ix_brb_pl_pendiente (pendiente_id),
    CONSTRAINT fk_brb_pl_pendiente FOREIGN KEY (pendiente_id) REFERENCES brb_pendientes (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;


-- ---------------------------------------------------------------------
-- 2026-11-25  BARBERÍAS: Abonos a los pendientes de pago y ajustes de la
--   organización.
--   SOLO AGREGA 2 tablas nuevas brb_*. No modifica tablas existentes ni
--   datos, y no toca otros módulos ni kapps_db.
--   brb_pendiente_abonos: cada pago de un pendiente (parcial o el último)
--   es un cobro normal en brb_cobros, con su ticket; esta tabla lo liga al
--   pendiente. Saldo = brb_pendientes.total - suma de sus abonos.
--   brb_ajustes: ajustes de la organización que decide su administrador
--   general en TX (hoy: 'abonos' = permitir abonos). Sin fila = valor de
--   fábrica (abonos permitidos).
--   Ejecutar con el esquema de datos seleccionado (USE tx; o USE tx_pre;).
--   Idempotente. Requiere la sección «Pendientes de pago».
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS brb_pendiente_abonos (
    id            INT NOT NULL AUTO_INCREMENT,
    pendiente_id  INT NOT NULL,
    cobro_id      INT NOT NULL COMMENT 'brb_cobros.id del pago (con su ticket)',
    monto         DECIMAL(10,2) NOT NULL,
    cuenta_id     INT NOT NULL COMMENT 'kapps_db.accounts.id de quien lo cobró',
    fecha_utc     DATETIME NOT NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_brb_pa_cobro (cobro_id),
    KEY ix_brb_pa_pendiente (pendiente_id),
    CONSTRAINT fk_brb_pa_pendiente FOREIGN KEY (pendiente_id) REFERENCES brb_pendientes (id) ON DELETE CASCADE,
    CONSTRAINT fk_brb_pa_cobro FOREIGN KEY (cobro_id) REFERENCES brb_cobros (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS brb_ajustes (
    kapp_id          INT NOT NULL,
    clave            VARCHAR(40) NOT NULL COMMENT 'abonos = permitir abonos a los pendientes de pago (1/0)',
    valor            VARCHAR(200) NOT NULL,
    cuenta_id        INT NOT NULL COMMENT 'kapps_db.accounts.id de quien lo cambió',
    actualizado_utc  DATETIME NOT NULL,
    PRIMARY KEY (kapp_id, clave)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;


-- ---------------------------------------------------------------------
-- 2026-11-26  SOPORTE: tickets de los usuarios de TX, atendidos en Admin.
--   SOLO AGREGA 3 tablas nuevas en kapps_db (compartidas por todas las
--   KAPP, como accounts) y 7 filas en kapps_db.tx_params_cat: el parámetro
--   «Correo de tickets» (categoría TICKETS) de cada módulo, vacío por
--   defecto, que Admin muestra en la configuración de cada KAPP. No
--   modifica tablas ni parámetros existentes.
--   Fechas en UTC. Idempotente.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS kapps_db.soporte_tickets (
    id                  INT NOT NULL AUTO_INCREMENT,
    kapp_id             INT NOT NULL,
    cuenta_id           INT NOT NULL COMMENT 'kapps_db.accounts.id de quien lo creó',
    modulo_id           INT NOT NULL COMMENT 'kapps_db.kapps_modules_cat.id abierto al crearlo',
    titulo              VARCHAR(120) NOT NULL,
    descripcion         TEXT NOT NULL,
    estado              VARCHAR(12) NOT NULL DEFAULT 'enviado' COMMENT 'enviado | recibido | en_proceso | esperando | resuelto',
    pagina              VARCHAR(255) NULL COMMENT 'Ruta de TX desde la que se reportó',
    navegador           VARCHAR(255) NULL,
    correo_aviso        VARCHAR(200) NULL COMMENT 'A dónde se avisó al crearlo',
    creado_utc          DATETIME NOT NULL,
    actualizado_utc     DATETIME NOT NULL,
    resuelto_utc        DATETIME NULL,
    ultimo_soporte_utc  DATETIME NULL COMMENT 'Último cambio visible hecho por soporte',
    visto_usuario_utc   DATETIME NULL COMMENT 'Cuándo lo vio por última vez quien lo creó',
    PRIMARY KEY (id),
    KEY ix_soporte_estado (estado, creado_utc),
    KEY ix_soporte_kapp (kapp_id),
    KEY ix_soporte_cuenta (cuenta_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.soporte_ticket_eventos (
    id            INT NOT NULL AUTO_INCREMENT,
    ticket_id     INT NOT NULL,
    autor         VARCHAR(8) NOT NULL COMMENT 'usuario | soporte | sistema',
    cuenta_id     INT NULL,
    tipo          VARCHAR(8) NOT NULL COMMENT 'mensaje | estado',
    estado_nuevo  VARCHAR(12) NULL,
    texto         TEXT NULL,
    interno       TINYINT(1) NOT NULL DEFAULT 0 COMMENT '1 = nota de soporte que el usuario no ve',
    fecha_utc     DATETIME NOT NULL,
    PRIMARY KEY (id),
    KEY ix_soporte_ev_ticket (ticket_id, id),
    CONSTRAINT fk_soporte_ev_ticket FOREIGN KEY (ticket_id) REFERENCES kapps_db.soporte_tickets (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.soporte_ticket_adjuntos (
    id         INT NOT NULL AUTO_INCREMENT,
    ticket_id  INT NOT NULL,
    mime       VARCHAR(40) NOT NULL,
    datos      MEDIUMBLOB NOT NULL,
    bytes      INT NOT NULL,
    fecha_utc  DATETIME NOT NULL,
    PRIMARY KEY (id),
    KEY ix_soporte_adj_ticket (ticket_id),
    CONSTRAINT fk_soporte_adj_ticket FOREIGN KEY (ticket_id) REFERENCES kapps_db.soporte_tickets (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

INSERT INTO kapps_db.tx_params_cat
    (module_id, nombre, descripcion, estado, html_type, html_additional, category, customizable, required, `system`, default_value)
SELECT c.id, 'Correo de tickets', 'Recibe los tickets de soporte del módulo', 1, 'email', 'multiple maxlength=200', 'TICKETS', 1, 0, 1, ''
FROM kapps_db.kapps_modules_cat c
WHERE c.id IN (1, 2, 3, 4, 5, 6, 9)
  AND NOT EXISTS (SELECT 1 FROM kapps_db.tx_params_cat p WHERE p.module_id = c.id AND p.category = 'TICKETS');


-- ---------------------------------------------------------------------
-- 2026-11-24  Activar/desactivar máquinas (DESPACHO) y productos (INVENTARIO)
--             + bitácora de cambios
--   * Campo de sistema ACTIVO: Admin › Campos lo activa por KAPP en la
--     pantalla CLIENTE de Despacho (20) y/o PRODUCTO (21). Sin fila de
--     dato = activo; valor '0' = desactivado. TX usa estos ids fijos.
--   * bitacora_cambios: altas y modificaciones de productos, lotes y
--     máquinas (los movimientos de inventario siguen en inv_lotes_log).
--   * Parámetro "Bitácora de cambios" (CONFIGURACION). Desactivar y
--     reactivar se registran siempre.
--   * Índice por fecha en inv_lotes_log (MyISAM): bloquea escrituras unos
--     segundos mientras se crea; aplicar fuera del horario de despachos.
--   Solo agrega: no modifica ni borra datos existentes.
-- ---------------------------------------------------------------------
SET NAMES utf8mb4;  -- el nombre del parámetro lleva tilde: que no dependa del cliente con que se aplique
INSERT INTO ctz_base (id, id_module_cat, id_module_screen, field_name, id_field_type, is_customizable, is_active)
SELECT 20, 5, 4, 'ACTIVO', 4, 1, 1 FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM ctz_base WHERE id = 20);

INSERT INTO ctz_base (id, id_module_cat, id_module_screen, field_name, id_field_type, is_customizable, is_active)
SELECT 21, 3, 1, 'ACTIVO', 4, 1, 1 FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM ctz_base WHERE id = 21);

CREATE TABLE IF NOT EXISTS bitacora_cambios (
    id          INT NOT NULL AUTO_INCREMENT,
    kapp_id     INT NOT NULL,
    entidad     VARCHAR(10) NOT NULL COMMENT 'producto | lote | maquina',
    entidad_id  INT NOT NULL,
    accion      VARCHAR(12) NOT NULL COMMENT 'crear | modificar | desactivar | reactivar | parlevel',
    id_usuario  INT NULL,
    fecha       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT 'hora de la sesión (-6:00), igual que inv_lotes_log',
    detalle     JSON NULL COMMENT '[{campo, antes, despues}]',
    PRIMARY KEY (id),
    KEY ix_bitacora_kapp_fecha (kapp_id, fecha),
    KEY ix_bitacora_entidad (kapp_id, entidad, entidad_id, fecha)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

INSERT INTO kapps_db.tx_params_cat
    (module_id, nombre, descripcion, estado, html_type, category, customizable, required, `system`, default_value)
SELECT 6, 'Bitácora de cambios', 'Registra cambios de productos y máquinas', 1, 'CHECKBOX', 'PARAMETERS', 1, 1, 1, '0'
FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.tx_params_cat WHERE module_id = 6 AND nombre = 'Bitácora de cambios');

SET @ill_idx := (SELECT COUNT(*) FROM information_schema.statistics
                 WHERE table_schema = DATABASE() AND table_name = 'inv_lotes_log' AND index_name = 'idx_fecha');
SET @ill_sql := IF(@ill_idx = 0, 'ALTER TABLE inv_lotes_log ADD INDEX idx_fecha (fecha)', 'SELECT 1');
PREPARE ill_stmt FROM @ill_sql;
EXECUTE ill_stmt;
DEALLOCATE PREPARE ill_stmt;


-- ---------------------------------------------------------------------
-- 2026-11-30  BARBERÍAS: un cobro pagado con varias formas de pago
--   (parte en efectivo, parte por SINPE, etc.).
--   SOLO AGREGA la tabla brb_cobro_pagos y la llena con una fila por cada
--   cobro que ya existe (su forma de pago por el total). No modifica
--   tablas existentes ni datos, y no toca otros módulos ni kapps_db.
--   Cada cobro tiene una fila por forma de pago; la suma es su total.
--   brb_cobros.forma_pago queda con la forma si es una sola, o 'mixto'.
--   Los reportes por forma de pago salen de esta tabla.
--   Ejecutar con el esquema de datos seleccionado (USE tx; o USE tx_pre;).
--   Idempotente: correrlo antes de desplegar TX y otra vez justo después
--   (llena los cobros que se hayan hecho entre ambos pasos).
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS brb_cobro_pagos (
    id              INT NOT NULL AUTO_INCREMENT,
    cobro_id        INT NOT NULL,
    forma_pago      VARCHAR(14) NOT NULL COMMENT 'efectivo | sinpe | tarjeta | transferencia',
    monto           DECIMAL(10,2) NOT NULL,
    referencia      VARCHAR(60) NULL COMMENT 'Comprobante SINPE, transferencia o voucher',
    PRIMARY KEY (id),
    KEY ix_brb_cp_cobro (cobro_id),
    KEY ix_brb_cp_forma (forma_pago),
    CONSTRAINT fk_brb_cp_cobro FOREIGN KEY (cobro_id) REFERENCES brb_cobros (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

INSERT INTO brb_cobro_pagos (cobro_id, forma_pago, monto, referencia)
SELECT k.id, k.forma_pago, k.total, k.referencia
FROM brb_cobros k
WHERE k.forma_pago <> 'mixto'
  AND NOT EXISTS (SELECT 1 FROM brb_cobro_pagos p WHERE p.cobro_id = k.id);


-- ---------------------------------------------------------------------
-- 2026-12-04  Ingreso con Apple + Google y Apple ENCENDIDOS por defecto
--   Parámetro por kapp 'Login con Apple' (módulo 6 CONFIGURACION), igual
--   que 'Login con Google': aparece en Admin › Parámetros de cada KAPP.
--   Ambos pasan a default_value = 1: una KAPP sin valor propio los tiene
--   encendidos (quien ya lo apagó en Admin conserva su valor).
--   accounts.apple_sub: cuenta de Apple vinculada (claim sub), única en
--   toda la base. Se llena la primera vez que el usuario entra con Apple
--   (por correo verificado) y se borra si cambia el correo.
--   Idempotente.
-- ---------------------------------------------------------------------
INSERT INTO kapps_db.tx_params_cat
    (module_id, nombre, descripcion, estado, html_type, category, customizable, required, `system`, default_value)
SELECT 6, 'Login con Apple', 'Permite ingresar con una cuenta de Apple', 1, 'CHECKBOX', 'PARAMETERS', 1, 1, 1, '1'
FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.tx_params_cat WHERE module_id = 6 AND nombre = 'Login con Apple');

UPDATE kapps_db.tx_params_cat SET default_value = '1'
 WHERE module_id = 6 AND nombre IN ('Login con Google', 'Login con Apple');

SET @ap_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND column_name = 'apple_sub');
SET @ap_sql := IF(@ap_col = 0, 'ALTER TABLE kapps_db.accounts ADD COLUMN apple_sub VARCHAR(64) NULL COMMENT ''Cuenta de Apple vinculada (claim sub)''', 'SELECT 1');
PREPARE ap_stmt FROM @ap_sql;
EXECUTE ap_stmt;
DEALLOCATE PREPARE ap_stmt;

SET @ap_idx := (SELECT COUNT(*) FROM information_schema.statistics
                 WHERE table_schema = 'kapps_db' AND table_name = 'accounts' AND index_name = 'uq_accounts_apple_sub');
SET @ap_sql := IF(@ap_idx = 0, 'ALTER TABLE kapps_db.accounts ADD UNIQUE KEY uq_accounts_apple_sub (apple_sub)', 'SELECT 1');
PREPARE ap_stmt FROM @ap_sql;
EXECUTE ap_stmt;
DEALLOCATE PREPARE ap_stmt;


-- ---------------------------------------------------------------------
-- 2026-12-04  SaaS planes (Free / Pro / Deluxe) autoservicio
--   Tablas del esquema común (kapps_db), todas InnoDB. Sin FK hacia
--   kapps (MyISAM): kapp_id es una referencia lógica.
--   Límites: valor NULL = ilimitado; los booleanos van como 0/1.
--   Semillas: Free, Pro y Deluxe (inactivo), add-ons y parámetros.
--   Idempotente.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS kapps_db.saas_planes (
    id                  INT NOT NULL AUTO_INCREMENT,
    codigo              VARCHAR(20) NOT NULL COMMENT 'free | pro | deluxe',
    nombre              VARCHAR(60) NOT NULL,
    descripcion         VARCHAR(255) NULL,
    precio_mensual      DECIMAL(12,2) NOT NULL DEFAULT 0,
    moneda              CHAR(3) NOT NULL DEFAULT 'CRC',
    precio_incluye_iva  TINYINT NOT NULL DEFAULT 1,
    onvo_price_id       VARCHAR(80) NULL,
    dias_prueba         INT NOT NULL DEFAULT 0,
    visible             TINYINT NOT NULL DEFAULT 0,
    activo              TINYINT NOT NULL DEFAULT 1,
    orden               INT NOT NULL DEFAULT 0,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_planes_codigo (codigo)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_plan_limites (
    plan_id     INT NOT NULL,
    clave       VARCHAR(40) NOT NULL,
    valor       INT NULL COMMENT 'NULL = ilimitado',
    PRIMARY KEY (plan_id, clave),
    CONSTRAINT fk_saas_pl_plan FOREIGN KEY (plan_id) REFERENCES kapps_db.saas_planes (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_addons (
    id              INT NOT NULL AUTO_INCREMENT,
    codigo          VARCHAR(30) NOT NULL,
    nombre          VARCHAR(60) NOT NULL,
    precio_mensual  DECIMAL(12,2) NOT NULL DEFAULT 0,
    onvo_price_id   VARCHAR(80) NULL,
    clave           VARCHAR(40) NOT NULL COMMENT 'Clave de límite que modifica',
    incremento      INT NOT NULL DEFAULT 1,
    activo          TINYINT NOT NULL DEFAULT 0,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_addons_codigo (codigo)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_plan_addons (
    plan_id     INT NOT NULL,
    addon_id    INT NOT NULL,
    PRIMARY KEY (plan_id, addon_id),
    CONSTRAINT fk_saas_pa_plan FOREIGN KEY (plan_id) REFERENCES kapps_db.saas_planes (id) ON DELETE CASCADE,
    CONSTRAINT fk_saas_pa_addon FOREIGN KEY (addon_id) REFERENCES kapps_db.saas_addons (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_suscripciones (
    id                      INT NOT NULL AUTO_INCREMENT,
    kapp_id                 INT NOT NULL,
    plan_id                 INT NOT NULL,
    estado                  ENUM('activa','pendiente_pago','morosa','cancelada_fin_periodo','degradada') NOT NULL DEFAULT 'activa',
    onvo_customer_id        VARCHAR(80) NULL,
    onvo_subscription_id    VARCHAR(80) NULL,
    onvo_payment_method_id  VARCHAR(80) NULL,
    periodo_fin             DATETIME NULL,
    gracia_hasta            DATETIME NULL,
    pro_pendiente_desde     DATETIME NULL,
    valores_previos         TEXT NULL COMMENT 'JSON con licencias/caja previas a aplicar el plan',
    creado                  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    actualizado             DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_susc_kapp (kapp_id),
    KEY ix_saas_susc_plan (plan_id),
    KEY ix_saas_susc_estado (estado),
    CONSTRAINT fk_saas_susc_plan FOREIGN KEY (plan_id) REFERENCES kapps_db.saas_planes (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_suscripcion_addons (
    suscripcion_id  INT NOT NULL,
    addon_id        INT NOT NULL,
    cantidad        INT NOT NULL DEFAULT 1,
    origen          ENUM('admin','onvo') NOT NULL DEFAULT 'admin',
    PRIMARY KEY (suscripcion_id, addon_id),
    CONSTRAINT fk_saas_sa_susc FOREIGN KEY (suscripcion_id) REFERENCES kapps_db.saas_suscripciones (id) ON DELETE CASCADE,
    CONSTRAINT fk_saas_sa_addon FOREIGN KEY (addon_id) REFERENCES kapps_db.saas_addons (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_eventos_onvo (
    id          INT NOT NULL AUTO_INCREMENT,
    event_id    VARCHAR(80) NOT NULL,
    tipo        VARCHAR(60) NOT NULL,
    payload     TEXT NULL,
    procesado   TINYINT NOT NULL DEFAULT 0,
    recibido    DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_ev_event (event_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_registros (
    id          INT NOT NULL AUTO_INCREMENT,
    token       VARCHAR(80) NOT NULL,
    email       VARCHAR(255) NOT NULL,
    datos       TEXT NULL COMMENT 'JSON con los datos del registro',
    plan_codigo VARCHAR(20) NOT NULL,
    ip          VARCHAR(45) NULL,
    expira      DATETIME NOT NULL,
    usado       TINYINT NOT NULL DEFAULT 0,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_reg_token (token),
    KEY ix_saas_reg_email (email)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_cobros (
    id              INT NOT NULL AUTO_INCREMENT,
    kapp_id         INT NOT NULL,
    suscripcion_id  INT NULL,
    onvo_id         VARCHAR(80) NOT NULL,
    monto           DECIMAL(12,2) NOT NULL,
    moneda          CHAR(3) NOT NULL DEFAULT 'CRC',
    fecha           DATETIME NOT NULL,
    tipo            ENUM('inicial','renovacion') NOT NULL DEFAULT 'inicial',
    alerta          TINYINT NOT NULL DEFAULT 0 COMMENT '1 = cobro de suscripción cancelada/degradada (reembolso manual)',
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_cobros_onvo (onvo_id),
    KEY ix_saas_cobros_kapp (kapp_id),
    KEY ix_saas_cobros_susc (suscripcion_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_parametros (
    clave   VARCHAR(40) NOT NULL,
    valor   VARCHAR(255) NULL,
    PRIMARY KEY (clave)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_registros_ip (
    ip      VARCHAR(45) NOT NULL,
    creado  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    KEY ix_saas_rip_ip (ip, creado)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_tareas (
    nombre        VARCHAR(40) NOT NULL,
    ultima_fecha  DATE NULL,
    PRIMARY KEY (nombre)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

-- Semillas: planes
INSERT INTO kapps_db.saas_planes (codigo, nombre, descripcion, precio_mensual, moneda, precio_incluye_iva, dias_prueba, visible, activo, orden)
SELECT 'free', 'Free', 'Plan gratuito', 0, 'CRC', 1, 0, 1, 1, 1 FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_planes WHERE codigo = 'free');
INSERT INTO kapps_db.saas_planes (codigo, nombre, descripcion, precio_mensual, moneda, precio_incluye_iva, dias_prueba, visible, activo, orden)
SELECT 'pro', 'Pro', 'Plan Pro', 0, 'CRC', 1, 0, 0, 1, 2 FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_planes WHERE codigo = 'pro');
INSERT INTO kapps_db.saas_planes (codigo, nombre, descripcion, precio_mensual, moneda, precio_incluye_iva, dias_prueba, visible, activo, orden)
SELECT 'deluxe', 'Deluxe', 'Plan Deluxe', 0, 'CRC', 1, 0, 0, 0, 3 FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_planes WHERE codigo = 'deluxe');

-- Semillas: límites (Free; Pro y Deluxe comparten valores)
INSERT INTO kapps_db.saas_plan_limites (plan_id, clave, valor)
SELECT p.id, v.clave, v.valor
FROM kapps_db.saas_planes p
JOIN (
    SELECT 'free' AS codigo, 'usuarios' AS clave, 1 AS valor UNION ALL
    SELECT 'free', 'sucursales', 1 UNION ALL
    SELECT 'free', 'barberos', 1 UNION ALL
    SELECT 'free', 'citas_dia', 8 UNION ALL
    SELECT 'free', 'qr', 1 UNION ALL
    SELECT 'free', 'correo', 1 UNION ALL
    SELECT 'free', 'whatsapp', 0 UNION ALL
    SELECT 'free', 'caja', 0 UNION ALL
    SELECT 'pro', 'usuarios', 4 UNION ALL
    SELECT 'pro', 'sucursales', 1 UNION ALL
    SELECT 'pro', 'barberos', 3 UNION ALL
    SELECT 'pro', 'citas_dia', NULL UNION ALL
    SELECT 'pro', 'qr', 1 UNION ALL
    SELECT 'pro', 'correo', 1 UNION ALL
    SELECT 'pro', 'whatsapp', 1 UNION ALL
    SELECT 'pro', 'caja', 1 UNION ALL
    SELECT 'deluxe', 'usuarios', 4 UNION ALL
    SELECT 'deluxe', 'sucursales', 1 UNION ALL
    SELECT 'deluxe', 'barberos', 3 UNION ALL
    SELECT 'deluxe', 'citas_dia', NULL UNION ALL
    SELECT 'deluxe', 'qr', 1 UNION ALL
    SELECT 'deluxe', 'correo', 1 UNION ALL
    SELECT 'deluxe', 'whatsapp', 1 UNION ALL
    SELECT 'deluxe', 'caja', 1
) v ON v.codigo = p.codigo
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_plan_limites l WHERE l.plan_id = p.id AND l.clave = v.clave);

-- Semillas: add-ons
INSERT INTO kapps_db.saas_addons (codigo, nombre, precio_mensual, clave, incremento, activo)
SELECT 'barbero_extra', 'Barbero extra', 0, 'barberos', 1, 0 FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_addons WHERE codigo = 'barbero_extra');
INSERT INTO kapps_db.saas_addons (codigo, nombre, precio_mensual, clave, incremento, activo)
SELECT 'whatsapp', 'WhatsApp', 0, 'whatsapp', 1, 0 FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_addons WHERE codigo = 'whatsapp');

-- Semillas: parámetros y tarea diaria
INSERT INTO kapps_db.saas_parametros (clave, valor)
SELECT 'dias_gracia_pago', '7' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_parametros WHERE clave = 'dias_gracia_pago');

INSERT INTO kapps_db.saas_tareas (nombre, ultima_fecha)
SELECT 'diaria', '2000-01-01' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_tareas WHERE nombre = 'diaria');


-- 2026-12-04  SaaS: el límite de citas por día cuenta brb_citas por KAPP y día (rango de inicio_utc); sin este índice la
--   lectura con bloqueo recorría y bloqueaba toda la tabla (todas las KAPPs). Se ejecuta en el esquema de datos de TX.
SET @ck_idx := (SELECT COUNT(*) FROM information_schema.statistics
                 WHERE table_schema = DATABASE() AND table_name = 'brb_citas' AND index_name = 'ix_brb_citas_kapp_inicio');
SET @ck_sql := IF(@ck_idx = 0, 'ALTER TABLE brb_citas ADD KEY ix_brb_citas_kapp_inicio (kapp_id, inicio_utc)', 'SELECT 1');
PREPARE ck_stmt FROM @ck_sql;
EXECUTE ck_stmt;
DEALLOCATE PREPARE ck_stmt;


-- 2026-12-04  SaaS: modelo prepago (pagos por SINPE de 1, 3, 6 o 12 meses). saas_pagos_prepago guarda cada pago (SINPE vía ONVO
--   o SINPE directo con comprobante); saas_comprobantes guarda la imagen o PDF del comprobante (admin y TX son apps separadas).
CREATE TABLE IF NOT EXISTS kapps_db.saas_pagos_prepago (
    id                      INT NOT NULL AUTO_INCREMENT,
    kapp_id                 INT NOT NULL,
    suscripcion_id          INT NOT NULL,
    plan_id                 INT NOT NULL,
    metodo                  ENUM('sinpe_onvo','sinpe_directo') NOT NULL,
    meses                   TINYINT NOT NULL,
    monto                   DECIMAL(12,2) NOT NULL,
    moneda                  CHAR(3) NOT NULL DEFAULT 'CRC',
    estado                  ENUM('pendiente','pagado','rechazado','vencido') NOT NULL DEFAULT 'pendiente',
    referencia              VARCHAR(80) NULL,
    onvo_payment_intent_id  VARCHAR(80) NULL,
    motivo_rechazo          VARCHAR(255) NULL,
    creado                  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    resuelto                DATETIME NULL,
    resuelto_por            VARCHAR(80) NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_pp_intent (onvo_payment_intent_id),
    KEY ix_saas_pp_kapp (kapp_id, estado),
    KEY ix_saas_pp_susc (suscripcion_id),
    KEY ix_saas_pp_estado (estado, creado)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_comprobantes (
    pago_id     INT NOT NULL,
    mime        VARCHAR(40) NOT NULL,
    nombre      VARCHAR(120) NOT NULL,
    contenido   MEDIUMBLOB NOT NULL,
    PRIMARY KEY (pago_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;


-- 2026-12-04  SaaS: parámetros del SINPE directo con comprobante (se configuran en Admin, Planes SaaS > Parámetros). Vacíos = la opción no se ofrece.
INSERT INTO kapps_db.saas_parametros (clave, valor)
SELECT 'sinpe_numero', '' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_parametros WHERE clave = 'sinpe_numero');

INSERT INTO kapps_db.saas_parametros (clave, valor)
SELECT 'sinpe_titular', '' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_parametros WHERE clave = 'sinpe_titular');


-- 2026-12-04  SaaS: el canal 'whatsapp' (8 caracteres) no cabía en brb_notificaciones.canal VARCHAR(6).
-- Solo se ensancha si aún mide menos de 10; conserva juego de caracteres, collation y NOT NULL sin default.
SET @wa_len := (SELECT CHARACTER_MAXIMUM_LENGTH FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'brb_notificaciones' AND column_name = 'canal');
SET @wa_sql := IF(@wa_len IS NOT NULL AND @wa_len < 10,
    "ALTER TABLE brb_notificaciones MODIFY canal VARCHAR(10) CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci NOT NULL COMMENT 'email | sms | whatsapp'",
    'SELECT 1');
PREPARE wa_stmt FROM @wa_sql;
EXECUTE wa_stmt;
DEALLOCATE PREPARE wa_stmt;



-- ---------------------------------------------------------------------
-- 2026-12-05  SaaS: catálogo versionado (planes y paquetes de WhatsApp), saldo por lotes, compras, términos,
--   reembolsos y alertas. Nada rige hasta «Publicar»: todo nace 'borrador'. Única excepción: la v1 de un plan que
--   ya tiene suscripciones nace 'publicada' (para que siga funcionando igual). Las v1 se construyen DESDE las filas
--   actuales de saas_planes / saas_plan_limites (valores del usuario); las semillas solo rellenan lo que no existe.
--   No se actualiza ni se borra nada existente. Idempotente.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS kapps_db.saas_plan_versiones (
    id              INT NOT NULL AUTO_INCREMENT,
    plan_id         INT NOT NULL,
    numero          INT NOT NULL,
    codigo          VARCHAR(30) NOT NULL COMMENT 'PLAN-vN, p. ej. PRO-v1',
    precio_mensual  DECIMAL(12,2) NOT NULL DEFAULT 0,
    wa_incluidos    INT NOT NULL DEFAULT 0 COMMENT 'Mensajes de WhatsApp incluidos por ciclo',
    estado          ENUM('borrador','publicada','retirada') NOT NULL DEFAULT 'borrador',
    onvo_price_id   VARCHAR(80) NULL,
    creado          DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    publicado       DATETIME NULL,
    publicado_por   VARCHAR(80) NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_pv_codigo (codigo),
    UNIQUE KEY uq_saas_pv_plan_num (plan_id, numero),
    CONSTRAINT fk_saas_pv_plan FOREIGN KEY (plan_id) REFERENCES kapps_db.saas_planes (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_plan_version_limites (
    version_id  INT NOT NULL,
    clave       VARCHAR(40) NOT NULL,
    valor       INT NULL COMMENT 'NULL = ilimitado',
    PRIMARY KEY (version_id, clave),
    CONSTRAINT fk_saas_pvl_version FOREIGN KEY (version_id) REFERENCES kapps_db.saas_plan_versiones (id) ON DELETE CASCADE
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_paquetes (
    id      INT NOT NULL AUTO_INCREMENT,
    codigo  VARCHAR(20) NOT NULL,
    tipo    ENUM('whatsapp_mensajes') NOT NULL DEFAULT 'whatsapp_mensajes',
    activo  TINYINT NOT NULL DEFAULT 1,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_paq_codigo (codigo)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_paquete_versiones (
    id            INT NOT NULL AUTO_INCREMENT,
    paquete_id    INT NOT NULL,
    numero        INT NOT NULL,
    codigo        VARCHAR(30) NOT NULL COMMENT 'p. ej. WA500-v1',
    descriptor    VARCHAR(255) NOT NULL,
    mensajes      INT NOT NULL,
    vigencia_dias INT NOT NULL DEFAULT 30,
    venta_desde   DATETIME NULL,
    venta_hasta   DATETIME NULL,
    estado        ENUM('borrador','publicada','retirada') NOT NULL DEFAULT 'borrador',
    activo        TINYINT NOT NULL DEFAULT 1,
    publicado     DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_pqv_codigo (codigo),
    UNIQUE KEY uq_saas_pqv_paq_num (paquete_id, numero),
    CONSTRAINT fk_saas_pqv_paquete FOREIGN KEY (paquete_id) REFERENCES kapps_db.saas_paquetes (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_paquete_precios (
    id                  INT NOT NULL AUTO_INCREMENT,
    paquete_version_id  INT NOT NULL,
    plan_version_id     INT NOT NULL,
    precio              DECIMAL(12,2) NOT NULL COMMENT 'Colones, IVA incluido',
    estado              ENUM('borrador','publicada','retirada') NOT NULL DEFAULT 'borrador',
    creado              DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    publicado           DATETIME NULL,
    PRIMARY KEY (id),
    KEY ix_saas_pqp_paq (paquete_version_id, plan_version_id, estado),
    CONSTRAINT fk_saas_pqp_paquete FOREIGN KEY (paquete_version_id) REFERENCES kapps_db.saas_paquete_versiones (id),
    CONSTRAINT fk_saas_pqp_plan FOREIGN KEY (plan_version_id) REFERENCES kapps_db.saas_plan_versiones (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_promociones (
    id                   INT NOT NULL AUTO_INCREMENT,
    nombre               VARCHAR(80) NOT NULL,
    aplica               ENUM('plan','paquete') NOT NULL,
    plan_version_id      INT NOT NULL,
    paquete_version_id   INT NULL,
    tipo                 ENUM('porcentaje','monto') NOT NULL,
    valor                DECIMAL(12,2) NOT NULL,
    meses                INT NULL COMMENT 'Solo planes: meses con descuento',
    desde                DATETIME NOT NULL,
    hasta                DATETIME NOT NULL,
    estado               ENUM('borrador','publicada','retirada') NOT NULL DEFAULT 'borrador',
    onvo_price_id_promo  VARCHAR(80) NULL,
    PRIMARY KEY (id),
    KEY ix_saas_promo_plan (plan_version_id, estado),
    CONSTRAINT fk_saas_promo_plan FOREIGN KEY (plan_version_id) REFERENCES kapps_db.saas_plan_versiones (id),
    CONSTRAINT fk_saas_promo_paq FOREIGN KEY (paquete_version_id) REFERENCES kapps_db.saas_paquete_versiones (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_terminos (
    id         INT NOT NULL AUTO_INCREMENT,
    version    VARCHAR(20) NOT NULL COMMENT 'v1, v2...',
    texto      MEDIUMTEXT NOT NULL,
    estado     ENUM('borrador','publicada','retirada') NOT NULL DEFAULT 'borrador',
    publicado  DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_term_version (version)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_aceptaciones (
    id              INT NOT NULL AUTO_INCREMENT,
    kapp_id         INT NOT NULL,
    account_id      INT NULL,
    terminos_id     INT NOT NULL,
    concepto        ENUM('plan','paquete','cambio_plan','prepago') NOT NULL,
    referencia_id   INT NULL,
    clausula_texto  TEXT NOT NULL,
    clausula_hash   CHAR(64) NOT NULL,
    detalle_precio  JSON NULL,
    ip              VARCHAR(45) NULL,
    user_agent      VARCHAR(255) NULL,
    fecha           DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    KEY ix_saas_acep_kapp (kapp_id, fecha)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_wa_lotes (
    id          INT NOT NULL AUTO_INCREMENT,
    kapp_id     INT NOT NULL,
    origen      ENUM('incluido','paquete','cortesia') NOT NULL,
    compra_id   INT NULL,
    mensajes    INT NOT NULL,
    usados      INT NOT NULL DEFAULT 0,
    reservados  INT NOT NULL DEFAULT 0,
    desde       DATETIME NOT NULL,
    vence       DATETIME NOT NULL,
    creado      DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    KEY ix_saas_walotes_kapp_vence (kapp_id, vence)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_wa_movimientos (
    id               INT NOT NULL AUTO_INCREMENT,
    lote_id          INT NOT NULL,
    kapp_id          INT NOT NULL,
    notificacion_id  INT NULL,
    tipo             ENUM('reserva','consumo','liberacion','vencimiento','reembolso','acumulacion') NOT NULL,
    cantidad         INT NOT NULL,
    fecha            DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    KEY ix_saas_wamov_lote (lote_id),
    KEY ix_saas_wamov_kapp (kapp_id, fecha),
    KEY ix_saas_wamov_notif (notificacion_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_compras_paquete (
    id                      INT NOT NULL AUTO_INCREMENT,
    kapp_id                 INT NOT NULL,
    account_id              INT NULL,
    paquete_version_id      INT NOT NULL,
    precio_id               INT NOT NULL,
    promocion_snapshot      JSON NULL,
    monto                   DECIMAL(12,2) NOT NULL,
    iva                     DECIMAL(12,2) NOT NULL DEFAULT 0,
    estado                  ENUM('pendiente','pagado','rechazado','vencido','reembolsado') NOT NULL DEFAULT 'pendiente',
    onvo_payment_intent_id  VARCHAR(80) NULL,
    aceptacion_id           INT NULL,
    creado                  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    pagado                  DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_cp_intent (onvo_payment_intent_id),
    KEY ix_saas_cp_kapp (kapp_id, estado)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_reembolsos (
    id              INT NOT NULL AUTO_INCREMENT,
    kapp_id         INT NOT NULL,
    concepto        VARCHAR(20) NOT NULL COMMENT 'plan | paquete',
    referencia_id   INT NULL,
    monto           DECIMAL(12,2) NOT NULL,
    estado          ENUM('solicitado','aprobado','rechazado','hecho') NOT NULL DEFAULT 'solicitado',
    motivo          VARCHAR(255) NULL,
    solicitado      DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    resuelto        DATETIME NULL,
    resuelto_por    VARCHAR(80) NULL,
    onvo_refund_id  VARCHAR(80) NULL,
    PRIMARY KEY (id),
    KEY ix_saas_reemb_kapp (kapp_id, estado)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

CREATE TABLE IF NOT EXISTS kapps_db.saas_alertas_vistas (
    kapp_id     INT NOT NULL,
    account_id  INT NOT NULL,
    clave       VARCHAR(60) NOT NULL,
    fecha       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (kapp_id, account_id, clave)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

-- ALTER saas_suscripciones: versión contratada, ancla del ciclo, promoción, programación ONVO y bajada pendiente
SET @sv_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_suscripciones' AND column_name = 'plan_version_id');
SET @sv_sql := IF(@sv_col = 0,
    'ALTER TABLE kapps_db.saas_suscripciones
        ADD COLUMN plan_version_id INT NULL,
        ADD COLUMN ciclo_ancla DATE NULL,
        ADD COLUMN promo_snapshot JSON NULL,
        ADD COLUMN onvo_schedule_id VARCHAR(80) NULL,
        ADD COLUMN cambio_version_id INT NULL COMMENT ''Versión a la que baja en la próxima renovación''',
    'SELECT 1');
PREPARE sv_stmt FROM @sv_sql;
EXECUTE sv_stmt;
DEALLOCATE PREPARE sv_stmt;

-- ALTER saas_cobros: concepto, versión y IVA; tipo se amplía conservando 'inicial' y 'renovacion'
SET @co_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_cobros' AND column_name = 'concepto');
SET @co_sql := IF(@co_col = 0,
    'ALTER TABLE kapps_db.saas_cobros
        ADD COLUMN concepto ENUM(''plan'',''paquete'',''diferencia'',''prepago'',''reembolso'') NOT NULL DEFAULT ''plan'',
        ADD COLUMN version_codigo VARCHAR(30) NULL,
        ADD COLUMN iva DECIMAL(12,2) NULL',
    'SELECT 1');
PREPARE co_stmt FROM @co_sql;
EXECUTE co_stmt;
DEALLOCATE PREPARE co_stmt;

SET @ct_ok := (SELECT COUNT(*) FROM information_schema.columns
                WHERE table_schema = 'kapps_db' AND table_name = 'saas_cobros' AND column_name = 'tipo'
                  AND COLUMN_TYPE LIKE '%reembolso%');
SET @ct_sql := IF(@ct_ok = 0,
    'ALTER TABLE kapps_db.saas_cobros MODIFY tipo ENUM(''inicial'',''renovacion'',''plan'',''paquete'',''diferencia'',''prepago'',''reembolso'') NOT NULL DEFAULT ''inicial''',
    'SELECT 1');
PREPARE ct_stmt FROM @ct_sql;
EXECUTE ct_stmt;
DEALLOCATE PREPARE ct_stmt;

-- ALTER saas_pagos_prepago: versión del plan pagada
SET @pp_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_pagos_prepago' AND column_name = 'plan_version_id');
SET @pp_sql := IF(@pp_col = 0, 'ALTER TABLE kapps_db.saas_pagos_prepago ADD COLUMN plan_version_id INT NULL', 'SELECT 1');
PREPARE pp_stmt FROM @pp_sql;
EXECUTE pp_stmt;
DEALLOCATE PREPARE pp_stmt;

-- Migración: cada plan existente -> su v1 (precio y onvo_price_id actuales; publicada solo si hay suscripciones)
INSERT INTO kapps_db.saas_plan_versiones (plan_id, numero, codigo, precio_mensual, wa_incluidos, estado, onvo_price_id, publicado, publicado_por)
SELECT p.id, 1, CONCAT(UPPER(p.codigo), '-v1'), p.precio_mensual,
       CASE p.codigo WHEN 'pro' THEN 200 WHEN 'deluxe' THEN 500 ELSE 0 END,
       IF(EXISTS (SELECT 1 FROM kapps_db.saas_suscripciones s WHERE s.plan_id = p.id), 'publicada', 'borrador'),
       p.onvo_price_id,
       IF(EXISTS (SELECT 1 FROM kapps_db.saas_suscripciones s WHERE s.plan_id = p.id), NOW(), NULL),
       IF(EXISTS (SELECT 1 FROM kapps_db.saas_suscripciones s WHERE s.plan_id = p.id), 'migracion', NULL)
FROM kapps_db.saas_planes p
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_plan_versiones v WHERE v.plan_id = p.id AND v.numero = 1);

-- Límites de cada v1: copia de los límites actuales del plan, una sola vez (solo si la versión aún no tiene límites)
INSERT INTO kapps_db.saas_plan_version_limites (version_id, clave, valor)
SELECT v.id, l.clave, l.valor
FROM kapps_db.saas_plan_versiones v
JOIN kapps_db.saas_plan_limites l ON l.plan_id = v.plan_id
WHERE v.numero = 1
  AND NOT EXISTS (SELECT 1 FROM kapps_db.saas_plan_version_limites x WHERE x.version_id = v.id);

-- Semilla de DELUXE-v1 (3 sucursales, 10 barberos, citas ilimitadas, caja): solo rellena claves que no existan
INSERT INTO kapps_db.saas_plan_version_limites (version_id, clave, valor)
SELECT v.id, d.clave, d.valor
FROM kapps_db.saas_plan_versiones v
JOIN (
    SELECT 'sucursales' AS clave, 3 AS valor UNION ALL
    SELECT 'barberos', 10 UNION ALL
    SELECT 'citas_dia', NULL UNION ALL
    SELECT 'caja', 1
) d
WHERE v.codigo = 'DELUXE-v1' AND v.estado = 'borrador'
  AND NOT EXISTS (SELECT 1 FROM kapps_db.saas_plan_version_limites x WHERE x.version_id = v.id AND x.clave = d.clave);

-- Cada suscripción sin versión apunta a la v1 de su plan, solo mientras v1 sea la versión vigente del plan
-- (publicada, o borrador única sin versiones posteriores); si el catálogo ya avanzó, no se toca.
UPDATE kapps_db.saas_suscripciones s
JOIN kapps_db.saas_plan_versiones v ON v.plan_id = s.plan_id AND v.numero = 1
SET s.plan_version_id = v.id, s.actualizado = s.actualizado
WHERE s.plan_version_id IS NULL
  AND (v.estado = 'publicada'
       OR (v.estado = 'borrador'
           AND NOT EXISTS (SELECT 1 FROM kapps_db.saas_plan_versiones o WHERE o.plan_id = v.plan_id AND o.numero > 1)));

UPDATE kapps_db.saas_pagos_prepago pp
JOIN kapps_db.saas_plan_versiones v ON v.plan_id = pp.plan_id AND v.numero = 1
SET pp.plan_version_id = v.id
WHERE pp.plan_version_id IS NULL
  AND (v.estado = 'publicada'
       OR (v.estado = 'borrador'
           AND NOT EXISTS (SELECT 1 FROM kapps_db.saas_plan_versiones o WHERE o.plan_id = v.plan_id AND o.numero > 1)));

-- Si una v1 borrador ya tiene suscripciones y es la única versión del plan, pasa a publicada (suscriptor llegado después de la migración)
UPDATE kapps_db.saas_plan_versiones v
SET v.estado = 'publicada', v.publicado = NOW(), v.publicado_por = 'migracion'
WHERE v.numero = 1 AND v.estado = 'borrador'
  AND EXISTS (SELECT 1 FROM kapps_db.saas_suscripciones s WHERE s.plan_version_id = v.id)
  AND NOT EXISTS (SELECT 1 FROM kapps_db.saas_plan_versiones o WHERE o.plan_id = v.plan_id AND o.numero > 1);

-- Semillas: paquetes de WhatsApp (todo borrador, vigencia 30 días)
INSERT INTO kapps_db.saas_paquetes (codigo, tipo, activo)
SELECT s.codigo, 'whatsapp_mensajes', 1
FROM (
    SELECT 'WA100' AS codigo UNION ALL SELECT 'WA200' UNION ALL SELECT 'WA300' UNION ALL SELECT 'WA400' UNION ALL SELECT 'WA500'
) s
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_paquetes q WHERE q.codigo = s.codigo);

INSERT INTO kapps_db.saas_paquete_versiones (paquete_id, numero, codigo, descriptor, mensajes, vigencia_dias, estado, activo)
SELECT q.id, 1, CONCAT(q.codigo, '-v1'), CONCAT(s.mensajes, ' mensajes de WhatsApp'), s.mensajes, 30, 'borrador', 1
FROM kapps_db.saas_paquetes q
JOIN (
    SELECT 'WA100' AS codigo, 100 AS mensajes UNION ALL SELECT 'WA200', 200 UNION ALL SELECT 'WA300', 300
    UNION ALL SELECT 'WA400', 400 UNION ALL SELECT 'WA500', 500
) s ON s.codigo = q.codigo
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_paquete_versiones x WHERE x.paquete_id = q.id AND x.numero = 1);

-- Semillas: matriz (Pro y Deluxe compran los 5 paquetes; Free sin filas), en borrador
INSERT INTO kapps_db.saas_paquete_precios (paquete_version_id, plan_version_id, precio, estado)
SELECT pq.id, pl.id, pr.precio, 'borrador'
FROM kapps_db.saas_paquete_versiones pq
JOIN (
    SELECT 'WA100-v1' AS codigo, 1200 AS precio UNION ALL SELECT 'WA200-v1', 2000 UNION ALL SELECT 'WA300-v1', 2800
    UNION ALL SELECT 'WA400-v1', 3500 UNION ALL SELECT 'WA500-v1', 4200
) pr ON pr.codigo = pq.codigo
JOIN kapps_db.saas_plan_versiones pl ON pl.codigo IN ('PRO-v1', 'DELUXE-v1')
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_paquete_precios x
                   WHERE x.paquete_version_id = pq.id AND x.plan_version_id = pl.id);

-- Términos y condiciones v1 (borrador, texto base)
INSERT INTO kapps_db.saas_terminos (version, texto, estado)
SELECT 'v1',
       'Términos y condiciones del servicio. Los precios se expresan en colones con el IVA incluido. Los paquetes de mensajes de WhatsApp vencen a los 30 días de la compra; los mensajes no usados se pierden al vencer, salvo que se compre otro paquete antes del vencimiento. El cliente puede retractarse dentro de 8 días naturales desde cada contratación nueva; en un paquete se reembolsa la proporción de mensajes no utilizados y en un plan el pago completo. Las renovaciones no tienen retracto. Reclamos y consultas: por el canal de contacto indicado en la pantalla de compra.',
       'borrador'
FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_terminos WHERE version = 'v1');

INSERT INTO kapps_db.saas_parametros (clave, valor)
SELECT 'iva_porcentaje', '13' FROM DUAL
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_parametros WHERE clave = 'iva_porcentaje');

-- saas_wa_lotes.plan_version_id: versión de plan de la que sale un lote 'incluido' (compra_id queda para los lotes de paquete)
SET @wv_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_wa_lotes' AND column_name = 'plan_version_id');
SET @wv_sql := IF(@wv_col = 0,
    'ALTER TABLE kapps_db.saas_wa_lotes ADD COLUMN plan_version_id INT NULL COMMENT ''Versión de plan de un lote incluido''',
    'SELECT 1');
PREPARE wv_stmt FROM @wv_sql;
EXECUTE wv_stmt;
DEALLOCATE PREPARE wv_stmt;

-- Cambio de plan (opción B): bajada programada para el siguiente periodo (cambio_version_id sigue siendo «la versión que se contrata
-- mientras está en pendiente_pago») y registro de cada subida/bajada con su pago pendiente, aceptación y programación ONVO por reintentar
SET @bv_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_suscripciones' AND column_name = 'bajada_version_id');
SET @bv_sql := IF(@bv_col = 0,
    'ALTER TABLE kapps_db.saas_suscripciones ADD COLUMN bajada_version_id INT NULL COMMENT ''Versión a la que baja al iniciar el siguiente periodo''',
    'SELECT 1');
PREPARE bv_stmt FROM @bv_sql;
EXECUTE bv_stmt;
DEALLOCATE PREPARE bv_stmt;

CREATE TABLE IF NOT EXISTS kapps_db.saas_cambios_plan (
    id                      INT NOT NULL AUTO_INCREMENT,
    kapp_id                 INT NOT NULL,
    account_id              INT NULL,
    tipo                    ENUM('subida','bajada') NOT NULL,
    desde_version_id        INT NOT NULL,
    a_version_id            INT NOT NULL,
    monto                   DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT 'Diferencia proporcional con IVA incluido (subida)',
    iva                     DECIMAL(12,2) NOT NULL DEFAULT 0,
    moneda                  CHAR(3) NOT NULL DEFAULT 'CRC',
    dias_restantes          INT NULL,
    dias_periodo            INT NULL,
    periodo_fin             DATETIME NULL COMMENT 'Fin del periodo cuando se pidió el cambio',
    estado                  ENUM('pendiente','aplicado','rechazado','vencido','programado','anulado') NOT NULL,
    onvo_payment_intent_id  VARCHAR(80) NULL,
    aceptacion_id           INT NULL,
    onvo_programar          TINYINT NOT NULL DEFAULT 0 COMMENT '1 = falta programar el precio nuevo en ONVO (la tarea diaria lo reintenta)',
    creado                  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    resuelto                DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_cp_plan_intent (onvo_payment_intent_id),
    KEY ix_saas_cambios_kapp (kapp_id, estado)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

-- Retracto y reembolsos: quién lo pidió, su razón, el lote y los mensajes congelados (paquetes), el código de versión y la fecha del pago
-- (para contar el plazo); una sola solicitud por pago (concepto + referencia); y los movimientos que congelan y descongelan mensajes.
SET @rb_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_reembolsos' AND column_name = 'cuenta_id');
SET @rb_sql := IF(@rb_col = 0,
    'ALTER TABLE kapps_db.saas_reembolsos ADD COLUMN cuenta_id INT NULL COMMENT ''Cuenta que pidió el retracto'', ADD COLUMN razon VARCHAR(255) NULL COMMENT ''Razón escrita por quien pide el retracto'', ADD COLUMN lote_id INT NULL COMMENT ''Lote del paquete con mensajes congelados'', ADD COLUMN mensajes INT NULL COMMENT ''Mensajes congelados (paquete)'', ADD COLUMN version_codigo VARCHAR(30) NULL, ADD COLUMN pagado DATETIME NULL COMMENT ''Fecha del pago original (hora de Costa Rica)''',
    'SELECT 1');
PREPARE rb_stmt FROM @rb_sql;
EXECUTE rb_stmt;
DEALLOCATE PREPARE rb_stmt;

SET @rbu_idx := (SELECT COUNT(*) FROM information_schema.statistics
                  WHERE table_schema = 'kapps_db' AND table_name = 'saas_reembolsos' AND index_name = 'uq_saas_reemb_ref');
SET @rbu_sql := IF(@rbu_idx = 0,
    'ALTER TABLE kapps_db.saas_reembolsos ADD UNIQUE KEY uq_saas_reemb_ref (concepto, referencia_id)',
    'SELECT 1');
PREPARE rbu_stmt FROM @rbu_sql;
EXECUTE rbu_stmt;
DEALLOCATE PREPARE rbu_stmt;

SET @wm_tipo := (SELECT COUNT(*) FROM information_schema.columns
                  WHERE table_schema = 'kapps_db' AND table_name = 'saas_wa_movimientos' AND column_name = 'tipo'
                    AND column_type LIKE '%congelacion%');
SET @wm_sql := IF(@wm_tipo = 0,
    'ALTER TABLE kapps_db.saas_wa_movimientos MODIFY COLUMN tipo ENUM(''reserva'',''consumo'',''liberacion'',''vencimiento'',''reembolso'',''acumulacion'',''congelacion'',''descongelacion'') NOT NULL',
    'SELECT 1');
PREPARE wm_stmt FROM @wm_sql;
EXECUTE wm_stmt;
DEALLOCATE PREPARE wm_stmt;

-- Retracto de un paquete: la acumulación guarda el vencimiento anterior del lote y el lote nuevo que lo extendió, para poder deshacerla
SET @wp_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_wa_movimientos' AND column_name = 'vence_previo');
SET @wp_sql := IF(@wp_col = 0,
    'ALTER TABLE kapps_db.saas_wa_movimientos ADD COLUMN vence_previo DATETIME NULL COMMENT ''Vencimiento del lote antes de una acumulación (UTC)'', ADD COLUMN lote_origen_id INT NULL COMMENT ''Lote nuevo cuya compra causó la acumulación''',
    'SELECT 1');
PREPARE wp_stmt FROM @wp_sql;
EXECUTE wp_stmt;
DEALLOCATE PREPARE wp_stmt;

-- Reembolsos: historial de los ids de reembolso que ONVO reportó fallidos y marca de «resultado incierto» (timeout o 5xx al crearlo; se reintenta con la misma llave)
SET @ri_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_reembolsos' AND column_name = 'onvo_incierto');
SET @ri_sql := IF(@ri_col = 0,
    'ALTER TABLE kapps_db.saas_reembolsos ADD COLUMN onvo_refunds_fallidos VARCHAR(255) NULL COMMENT ''Ids de reembolsos de ONVO que fallaron, separados por coma'', ADD COLUMN onvo_incierto TINYINT NOT NULL DEFAULT 0 COMMENT ''1 = no se sabe si ONVO creó el reembolso (reintentar con la misma llave)''',
    'SELECT 1');
PREPARE ri_stmt FROM @ri_sql;
EXECUTE ri_stmt;
DEALLOCATE PREPARE ri_stmt;

-- Reembolsos: contador propio de intentos fallidos (sufijo de la llave de idempotencia) y lista de ids fallidos sin tope de largo (TEXT)
SET @ri_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_reembolsos' AND column_name = 'onvo_intentos');
SET @ri_sql := IF(@ri_col = 0,
    'ALTER TABLE kapps_db.saas_reembolsos ADD COLUMN onvo_intentos INT NOT NULL DEFAULT 0 COMMENT ''Intentos de reembolso que ONVO reportó fallidos (sufijo de la llave)'', MODIFY COLUMN onvo_refunds_fallidos TEXT NULL COMMENT ''Ids de reembolsos de ONVO que fallaron, separados por coma''',
    'SELECT 1');
PREPARE ri_stmt FROM @ri_sql;
EXECUTE ri_stmt;
DEALLOCATE PREPARE ri_stmt;

SET @ri_sql := IF(@ri_col = 0,
    'UPDATE kapps_db.saas_reembolsos SET onvo_intentos = LENGTH(onvo_refunds_fallidos) - LENGTH(REPLACE(onvo_refunds_fallidos, '','', '''')) + 1 WHERE onvo_refunds_fallidos IS NOT NULL AND onvo_refunds_fallidos <> ''''',
    'SELECT 1');
PREPARE ri_stmt FROM @ri_sql;
EXECUTE ri_stmt;
DEALLOCATE PREPARE ri_stmt;


-- Correo de la plataforma (Admin > Planes SaaS > Correo). La configuración vive en saas_parametros (claves correo_*; la contraseña cifrada con CONFIG_LLAVE).
-- Esta bitácora guarda quién y cuándo cambió qué campos; nunca los valores.
CREATE TABLE IF NOT EXISTS kapps_db.saas_correo_auditoria (
    id      INT NOT NULL AUTO_INCREMENT,
    fecha   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    actor   VARCHAR(80) NOT NULL,
    campos  VARCHAR(255) NOT NULL,
    PRIMARY KEY (id),
    KEY ix_saas_correo_aud_fecha (fecha)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

-- Tarea diaria del SaaS: avisos por correo de una sola vez, y marcas de último intento para que lo que no avanza no ocupe siempre el frente de la cola.
-- saas_avisos_enviados: llave única (kapp, clave). Quien la inserta (o retoma un `pendiente` viejo) envía el correo y, si el SMTP lo acepta, lo deja `enviado`.
CREATE TABLE IF NOT EXISTS kapps_db.saas_avisos_enviados (
    kapp_id  INT NOT NULL,
    clave    VARCHAR(80) NOT NULL COMMENT 'p. ej. por_vencer:20261220, wa100:i12:p0, renovacion:20261220',
    fecha    DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    estado   ENUM('pendiente','enviado') NOT NULL DEFAULT 'enviado',
    intento  DATETIME NULL COMMENT 'Último reclamo del aviso (reintento si quedó pendiente)',
    PRIMARY KEY (kapp_id, clave)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

SET @td1_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_avisos_enviados' AND column_name = 'estado');
SET @td1_sql := IF(@td1_col = 0,
    'ALTER TABLE kapps_db.saas_avisos_enviados ADD COLUMN estado ENUM(''pendiente'',''enviado'') NOT NULL DEFAULT ''enviado'' AFTER fecha',
    'SELECT 1');
PREPARE td1_stmt FROM @td1_sql;
EXECUTE td1_stmt;
DEALLOCATE PREPARE td1_stmt;

SET @td2_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_avisos_enviados' AND column_name = 'intento');
SET @td2_sql := IF(@td2_col = 0,
    'ALTER TABLE kapps_db.saas_avisos_enviados ADD COLUMN intento DATETIME NULL COMMENT ''Último reclamo del aviso (reintento si quedó pendiente)''',
    'SELECT 1');
PREPARE td2_stmt FROM @td2_sql;
EXECUTE td2_stmt;
DEALLOCATE PREPARE td2_stmt;

SET @td3_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_cambios_plan' AND column_name = 'intento_programar');
SET @td3_sql := IF(@td3_col = 0,
    'ALTER TABLE kapps_db.saas_cambios_plan ADD COLUMN intento_programar DATETIME NULL COMMENT ''Último reintento de programar el precio en ONVO''',
    'SELECT 1');
PREPARE td3_stmt FROM @td3_sql;
EXECUTE td3_stmt;
DEALLOCATE PREPARE td3_stmt;

SET @td4_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_cambios_plan' AND column_name = 'revisado');
SET @td4_sql := IF(@td4_col = 0,
    'ALTER TABLE kapps_db.saas_cambios_plan ADD COLUMN revisado DATETIME NULL COMMENT ''Última revisión del pago pendiente en ONVO (tarea diaria)''',
    'SELECT 1');
PREPARE td4_stmt FROM @td4_sql;
EXECUTE td4_stmt;
DEALLOCATE PREPARE td4_stmt;

SET @td5_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_compras_paquete' AND column_name = 'revisado');
SET @td5_sql := IF(@td5_col = 0,
    'ALTER TABLE kapps_db.saas_compras_paquete ADD COLUMN revisado DATETIME NULL COMMENT ''Última revisión del pago pendiente en ONVO (tarea diaria)''',
    'SELECT 1');
PREPARE td5_stmt FROM @td5_sql;
EXECUTE td5_stmt;
DEALLOCATE PREPARE td5_stmt;

SET @td6_col := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = 'kapps_db' AND table_name = 'saas_suscripciones' AND column_name = 'intento_programar');
SET @td6_sql := IF(@td6_col = 0,
    'ALTER TABLE kapps_db.saas_suscripciones ADD COLUMN intento_programar DATETIME NULL COMMENT ''Último reintento de programar la promoción en ONVO''',
    'SELECT 1');
PREPARE td6_stmt FROM @td6_sql;
EXECUTE td6_stmt;
DEALLOCATE PREPARE td6_stmt;


-- ---------------------------------------------------------------------
-- 2026-12-27  SaaS: Planes y Paquetes. Todo límite o función de un plan pasa a ser un paquete (módulo o masivo) y cada
--   versión de plan lista los paquetes que incluye. Solo AGREGA columnas y tablas: el código actual sigue funcionando.
--   Incluye saas_paquetes.destino y saas_plan_versiones.paquete_version_id, que el código ya usa y no tenían SQL.
--   Todo lo sembrado nace 'borrador'. Idempotente. Spec: tx/docs/superpowers/specs/2026-12-27-planes-paquetes-design.md
-- ---------------------------------------------------------------------
SET @pp1 := (SELECT COUNT(*) FROM information_schema.columns
              WHERE table_schema='kapps_db' AND table_name='saas_paquetes' AND column_name='destino');
SET @pp1_sql := IF(@pp1=0, 'ALTER TABLE kapps_db.saas_paquetes ADD COLUMN destino ENUM(''cliente'',''plan'') NOT NULL DEFAULT ''cliente''', 'SELECT 1');
PREPARE s FROM @pp1_sql; EXECUTE s; DEALLOCATE PREPARE s;

SET @pp2 := (SELECT COUNT(*) FROM information_schema.columns
              WHERE table_schema='kapps_db' AND table_name='saas_paquetes' AND column_name='clase');
SET @pp2_sql := IF(@pp2=0, 'ALTER TABLE kapps_db.saas_paquetes
      MODIFY tipo ENUM(''whatsapp_mensajes'',''citas_dia'',''caja'',''email'',''sucursal'',''barbero'',''usuario'') NOT NULL DEFAULT ''whatsapp_mensajes'',
      ADD COLUMN nombre VARCHAR(60) NULL,
      ADD COLUMN clase ENUM(''modulo'',''masivo'') NOT NULL DEFAULT ''masivo'',
      ADD COLUMN agregable TINYINT NOT NULL DEFAULT 1 COMMENT ''1 = se puede incluir u ofrecer en un plan''', 'SELECT 1');
PREPARE s FROM @pp2_sql; EXECUTE s; DEALLOCATE PREPARE s;

SET @pp3 := (SELECT COUNT(*) FROM information_schema.columns
              WHERE table_schema='kapps_db' AND table_name='saas_paquete_versiones' AND column_name='precio_base');
SET @pp3_sql := IF(@pp3=0, 'ALTER TABLE kapps_db.saas_paquete_versiones
      ADD COLUMN precio_base DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT ''Referencia; se cobra el de la matriz (saas_paquete_precios)'',
      ADD COLUMN cantidad INT NOT NULL DEFAULT 1 COMMENT ''Unidades que da una unidad del paquete''', 'SELECT 1');
PREPARE s FROM @pp3_sql; EXECUTE s; DEALLOCATE PREPARE s;
SET @pp3b_sql := IF(@pp3=0, 'UPDATE kapps_db.saas_paquete_versiones SET cantidad=mensajes WHERE mensajes>0', 'SELECT 1');
PREPARE s FROM @pp3b_sql; EXECUTE s; DEALLOCATE PREPARE s;

SET @pp4 := (SELECT COUNT(*) FROM information_schema.columns
              WHERE table_schema='kapps_db' AND table_name='saas_plan_versiones' AND column_name='paquete_version_id');
SET @pp4_sql := IF(@pp4=0, 'ALTER TABLE kapps_db.saas_plan_versiones ADD COLUMN paquete_version_id INT NULL COMMENT ''Paquete de WhatsApp incluido''', 'SELECT 1');
PREPARE s FROM @pp4_sql; EXECUTE s; DEALLOCATE PREPARE s;

SET @pp5 := (SELECT COUNT(*) FROM information_schema.columns
              WHERE table_schema='kapps_db' AND table_name='saas_plan_versiones' AND column_name='vigencia_meses');
SET @pp5_sql := IF(@pp5=0, 'ALTER TABLE kapps_db.saas_plan_versiones ADD COLUMN vigencia_meses TINYINT NOT NULL DEFAULT 1 COMMENT ''Duración de cada periodo pagado''', 'SELECT 1');
PREPARE s FROM @pp5_sql; EXECUTE s; DEALLOCATE PREPARE s;

CREATE TABLE IF NOT EXISTS kapps_db.saas_plan_version_paquetes (
    version_id          INT NOT NULL,
    paquete_version_id  INT NOT NULL,
    cantidad            INT NULL DEFAULT 1 COMMENT 'Unidades del paquete incluidas; NULL = ilimitado',
    PRIMARY KEY (version_id, paquete_version_id),
    CONSTRAINT fk_saas_pvp_version FOREIGN KEY (version_id) REFERENCES kapps_db.saas_plan_versiones (id) ON DELETE CASCADE,
    CONSTRAINT fk_saas_pvp_paquete FOREIGN KEY (paquete_version_id) REFERENCES kapps_db.saas_paquete_versiones (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

-- Módulos y cupos adicionales que una KAPP paga cada periodo (los WhatsApp extra siguen en saas_compras_paquete)
CREATE TABLE IF NOT EXISTS kapps_db.saas_suscripcion_paquetes (
    id                  INT NOT NULL AUTO_INCREMENT,
    suscripcion_id      INT NOT NULL,
    paquete_version_id  INT NOT NULL,
    cantidad            INT NOT NULL DEFAULT 1,
    precio              DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT 'Precio unitario pactado, IVA incluido',
    origen              ENUM('admin','onvo') NOT NULL DEFAULT 'admin',
    creado              DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    fin                 DATETIME NULL COMMENT 'NULL = vigente',
    PRIMARY KEY (id),
    KEY ix_saas_sp_susc (suscripcion_id, fin),
    CONSTRAINT fk_saas_sp_susc FOREIGN KEY (suscripcion_id) REFERENCES kapps_db.saas_suscripciones (id) ON DELETE CASCADE,
    CONSTRAINT fk_saas_sp_paquete FOREIGN KEY (paquete_version_id) REFERENCES kapps_db.saas_paquete_versiones (id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

UPDATE kapps_db.saas_paquetes SET nombre=CONCAT('WhatsApp ', SUBSTRING(codigo,3)) WHERE nombre IS NULL AND tipo='whatsapp_mensajes' AND codigo LIKE 'WA%';

-- Semillas: un paquete por función (destino 'plan' y versión en borrador: no salen a la venta hasta publicarlos)
INSERT INTO kapps_db.saas_paquetes (codigo, nombre, tipo, clase, destino, activo)
SELECT s.codigo, s.nombre, s.tipo, s.clase, 'plan', 1
FROM (
    SELECT 'SUCURSAL' AS codigo, 'Sucursal' AS nombre, 'sucursal' AS tipo, 'modulo' AS clase UNION ALL
    SELECT 'BARBERO', 'Barbero', 'barbero', 'modulo' UNION ALL
    SELECT 'CAJA', 'Caja', 'caja', 'modulo' UNION ALL
    SELECT 'EMAIL', 'Correo', 'email', 'modulo' UNION ALL
    SELECT 'CITAS', 'Citas diarias', 'citas_dia', 'masivo'
) s
WHERE NOT EXISTS (SELECT 1 FROM kapps_db.saas_paquetes q WHERE q.codigo=s.codigo);

-- WhatsApp incluido en los planes que hoy dan mensajes sin un paquete asignado
INSERT INTO kapps_db.saas_paquetes (codigo, nombre, tipo, clase, destino, activo)
SELECT DISTINCT CONCAT('WAINC', v.wa_incluidos), CONCAT('WhatsApp ', v.wa_incluidos, ' incluidos'), 'whatsapp_mensajes', 'masivo', 'plan', 1
FROM kapps_db.saas_plan_versiones v
WHERE v.wa_incluidos>0 AND v.paquete_version_id IS NULL
  AND NOT EXISTS (SELECT 1 FROM kapps_db.saas_paquetes q WHERE q.codigo=CONCAT('WAINC', v.wa_incluidos));

INSERT INTO kapps_db.saas_paquete_versiones (paquete_id, numero, codigo, descriptor, mensajes, cantidad, vigencia_dias, estado, activo)
SELECT q.id, 1, CONCAT(q.codigo,'-v1'), q.nombre,
       IF(q.codigo LIKE 'WAINC%', CAST(SUBSTRING(q.codigo,6) AS UNSIGNED), 0),
       IF(q.codigo LIKE 'WAINC%', CAST(SUBSTRING(q.codigo,6) AS UNSIGNED), 1), 30, 'borrador', 1
FROM kapps_db.saas_paquetes q
WHERE (q.codigo IN ('SUCURSAL','BARBERO','CAJA','EMAIL','CITAS') OR q.codigo LIKE 'WAINC%')
  AND NOT EXISTS (SELECT 1 FROM kapps_db.saas_paquete_versiones x WHERE x.paquete_id=q.id);

-- Los planes nacen sin paquetes: su composición se arma en Admin (ver el bloque 2026-12-28).

-- Ya no hay acumulación: cada paquete dura lo suyo (solo se corrige el borrador de los términos)
UPDATE kapps_db.saas_terminos SET texto=REPLACE(texto, ', salvo que se compre otro paquete antes del vencimiento', ' o al agotarse') WHERE estado='borrador';

-- ---------------------------------------------------------------------
-- 2026-12-27  SaaS: compra de adicionales («Agregar a su plan»). Idempotente.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS kapps_db.saas_compras_extra (
    id                      INT NOT NULL AUTO_INCREMENT,
    kapp_id                 INT NOT NULL,
    account_id              INT NULL,
    paquete_version_id      INT NOT NULL,
    plan_version_id         INT NOT NULL,
    precio                  DECIMAL(12,2) NOT NULL COMMENT 'Precio completo pactado, IVA incluido',
    monto                   DECIMAL(12,2) NOT NULL COMMENT 'Lo que se paga hoy, IVA incluido',
    iva                     DECIMAL(12,2) NOT NULL DEFAULT 0,
    estado                  ENUM('pendiente','pagado','rechazado','vencido') NOT NULL DEFAULT 'pendiente',
    onvo_payment_intent_id  VARCHAR(80) NULL,
    onvo_programar          TINYINT NOT NULL DEFAULT 0 COMMENT '1 = falta programar en ONVO el total de la renovación',
    suscripcion_paquete_id  INT NULL,
    aceptacion_id           INT NOT NULL,
    creado                  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    pagado                  DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_saas_ce_intent (onvo_payment_intent_id),
    KEY ix_saas_ce_kapp (kapp_id, estado)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4;

SET @ce_ok := (SELECT COUNT(*) FROM information_schema.columns
                WHERE table_schema = 'kapps_db' AND table_name = 'saas_aceptaciones' AND column_name = 'concepto' AND COLUMN_TYPE LIKE '%extra%');
SET @ce_sql := IF(@ce_ok = 0,
    'ALTER TABLE kapps_db.saas_aceptaciones MODIFY concepto ENUM(''plan'',''paquete'',''cambio_plan'',''prepago'',''extra'') NOT NULL', 'SELECT 1');
PREPARE ce_stmt FROM @ce_sql;
EXECUTE ce_stmt;
DEALLOCATE PREPARE ce_stmt;

-- ---------------------------------------------------------------------
-- 2026-12-28  SaaS: editor de planes. Idempotente.
--   nombre_recurso: cómo se le llama a lo que da un paquete de barbero (p. ej. Estilista).
--   orden: orden en que se agregó cada paquete al plan.
--   El paquete «Usuario» desaparece (los usuarios salen de los barberos + el dueño); solo se borra si sigue en borrador y sin uso.
-- ---------------------------------------------------------------------
SET @ed1 := (SELECT COUNT(*) FROM information_schema.columns
              WHERE table_schema='kapps_db' AND table_name='saas_paquete_versiones' AND column_name='nombre_recurso');
SET @ed1_sql := IF(@ed1=0, 'ALTER TABLE kapps_db.saas_paquete_versiones ADD COLUMN nombre_recurso VARCHAR(30) NULL', 'SELECT 1');
PREPARE s FROM @ed1_sql; EXECUTE s; DEALLOCATE PREPARE s;

SET @ed2 := (SELECT COUNT(*) FROM information_schema.columns
              WHERE table_schema='kapps_db' AND table_name='saas_plan_version_paquetes' AND column_name='orden');
SET @ed2_sql := IF(@ed2=0, 'ALTER TABLE kapps_db.saas_plan_version_paquetes ADD COLUMN orden SMALLINT NOT NULL DEFAULT 0', 'SELECT 1');
PREPARE s FROM @ed2_sql; EXECUTE s; DEALLOCATE PREPARE s;

CREATE TEMPORARY TABLE tmp_saas_usuario AS
SELECT v.id, v.paquete_id FROM kapps_db.saas_paquete_versiones v
JOIN kapps_db.saas_paquetes p ON p.id=v.paquete_id
WHERE p.tipo='usuario'
  AND NOT EXISTS (SELECT 1 FROM kapps_db.saas_paquete_versiones x WHERE x.paquete_id=p.id AND x.estado<>'borrador')
  AND NOT EXISTS (SELECT 1 FROM kapps_db.saas_suscripcion_paquetes sp
                    JOIN kapps_db.saas_paquete_versiones y ON y.id=sp.paquete_version_id WHERE y.paquete_id=p.id);
DELETE FROM kapps_db.saas_plan_version_paquetes WHERE paquete_version_id IN (SELECT id FROM tmp_saas_usuario);
DELETE FROM kapps_db.saas_paquete_precios WHERE paquete_version_id IN (SELECT id FROM tmp_saas_usuario);
DELETE FROM kapps_db.saas_paquete_versiones WHERE id IN (SELECT id FROM tmp_saas_usuario);
DELETE FROM kapps_db.saas_paquetes WHERE tipo='usuario' AND id IN (SELECT paquete_id FROM tmp_saas_usuario);
DROP TEMPORARY TABLE tmp_saas_usuario;

-- ---------------------------------------------------------------------
-- 2026-12-31: el horario de una barbería cuenta como configurado solo si alguien lo guardó
-- (rutas_admin._pasos_barberia cuenta filas barberia_horario en brb_auditoria). Las barberías
-- existentes con horario ya cargado (p. ej. el horario inicial de crear_barberia_inicial, o un
-- cliente legacy) reciben esa marca una vez, para no mostrarles de nuevo la guía de primeros pasos.
-- Solo corre el INSERT para barberías que tienen horario y aún no tienen esa marca. Correr una sola vez.
-- ---------------------------------------------------------------------
INSERT INTO brb_auditoria (kapp_id, barberia_id, cita_id, actor, cuenta_id, accion, detalle, fecha_utc)
SELECT b.kapp_id, b.id, NULL, 'sistema', NULL, 'barberia_horario', 'Horario existente (migración 2026-12-31)', UTC_TIMESTAMP()
FROM brb_barberias b
WHERE EXISTS (SELECT 1 FROM brb_horarios h WHERE h.barberia_id = b.id AND h.barbero_id IS NULL)
  AND NOT EXISTS (SELECT 1 FROM brb_auditoria a WHERE a.barberia_id = b.id AND a.accion = 'barberia_horario');
