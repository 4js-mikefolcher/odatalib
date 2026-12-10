################################################################################
# ODataSqlWriter.4gl
#
# The GENERIC insert / update / delete for a SQL-backed entity set: the write
# the framework performs when no EXECUTE callback overrides it (ODataWrite).
# It runs parameterised dynamic SQL through base.SqlHandle, in whatever
# transaction the caller has open: it never begins, commits or rolls back.
#
#   * Values are always BOUND (never concatenated), each with the program type
#     its Edm type implies, so strict engines (PostgreSQL) accept them.
#   * Identifiers go through ODataSqlProvider.qid(), exactly as for reads. The one
#     exception is the table of an INSERT into an entity with a database-generated
#     key, which stays unquoted so the driver can report the key (insertTarget).
#   * The payload is the canonical one ODataPayload builds (a before-callback may
#     have edited it). Every property in it is written, "readOnly" or not: a
#     callback is trusted to set a computed column. A property the entity does
#     not declare is a fault in the callback (500), never silently dropped.
#   * Keys are never updated: an UPDATE writes the non-key properties only.
#   * After an INSERT, sqlca.sqlerrd[2] is returned as generatedKey (the SERIAL /
#     identity value; verified on Informix, PostgreSQL, MariaDB, Oracle and
#     SQLite). Callers use it only for an entity whose key is database-generated.
#   * A failure is mapped from the SQLSTATE class (22 = data exception -> 400) or
#     the sqlcode to an HTTP status. The driver's error text is NEVER returned: it
#     names constraints and columns.
################################################################################
PACKAGE com.fourjs.odatalib

IMPORT util
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataConfig
IMPORT FGL com.fourjs.odatalib.ODataPayload
IMPORT FGL com.fourjs.odatalib.ODataSqlProvider

PRIVATE CONSTANT IDENT_FIRST =
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
PRIVATE CONSTANT IDENT_DIGITS = "0123456789"

PRIVATE CONSTANT DATA_DOES_NOT_FIT =
    "A value does not fit its column (too long or out of range)"

#+ INSERT one row from the payload. A payload with no property is 400.
PUBLIC FUNCTION insertRow(
    entity ODataTypes.T_ODataEntity, payload util.JSONObject)
    RETURNS ODataTypes.T_ODataSqlWriteResult
    DEFINE res ODataTypes.T_ODataSqlWriteResult
    DEFINE names DYNAMIC ARRAY OF STRING
    DEFINE cols, marks base.StringBuffer
    DEFINE sqlObj base.SqlHandle
    DEFINE i INTEGER
    DEFINE sql STRING
    DEFINE errNo, sqlCode, nativeCode INTEGER
    DEFINE stateText STRING
    # Propagate faults to the caller's exception boundary. Lexical and
    # module-scoped: governs every line after it in this module. See the full
    # rationale on the same directive in ODataService.
    WHENEVER ANY ERROR RAISE

    CALL payloadNames(entity, payload, FALSE, names) RETURNING res.*
    IF NOT res.ok THEN
        RETURN res
    END IF
    IF names.getLength() == 0 THEN
        RETURN failure(400, "BadRequest",
            "The request supplies no writable property", NULL)
    END IF

    LET cols = base.StringBuffer.create()
    LET marks = base.StringBuffer.create()
    FOR i = 1 TO names.getLength()
        IF i > 1 THEN
            CALL cols.append(", ")
            CALL marks.append(", ")
        END IF
        CALL cols.append(ODataSqlProvider.qid(ODataConfig.columnFor(entity, names[i])))
        CALL marks.append("?")
    END FOR
    LET sql = SFMT("INSERT INTO %1 (%2) VALUES (%3)",
        insertTarget(entity), cols.toString(), marks.toString())

    TRY
        LET sqlObj = base.SqlHandle.create()
        CALL sqlObj.prepare(sql)
        FOR i = 1 TO names.getLength()
            CALL bindValue(sqlObj, i, entityEdmType(entity, names[i]), payload, names[i])
        END FOR
        CALL sqlObj.execute()
        LET res.rowsAffected = sqlca.sqlerrd[3]
        IF sqlca.sqlerrd[2] > 0 THEN
            LET res.generatedKey = sqlca.sqlerrd[2]
        END IF
    CATCH
        LET errNo = status
        LET sqlCode = sqlca.sqlcode
        LET nativeCode = sqlca.sqlerrd[2]
        LET stateText = SQLSTATE
        RETURN sqlFailure(errNo, sqlCode, nativeCode, stateText)
    END TRY

    LET res.ok = TRUE
    RETURN res
END FUNCTION

#+ The table name an INSERT is written against. It is quoted like every other
#+ identifier (ODataSqlProvider.qid), with one exception: an entity whose key the
#+ DATABASE generates leaves a plain table name unquoted. The MariaDB, PostgreSQL
#+ and Oracle drivers report the generated key in sqlca.sqlerrd[2] only when they
#+ recognise the table in the INSERT, and they do not recognise a quoted one: the
#+ row is written but sqlerrd[2] stays 0, so the create fails with "the key could
#+ not be determined". (Quoted columns are fine; only the table name matters.)
#+ The price is that such a table name is then resolved by the engine's own case
#+ folding, as it is when no identifierQuote is set. A name that is not a plain
#+ identifier (a space, a hyphen) still has to be quoted.
PRIVATE FUNCTION insertTarget(entity ODataTypes.T_ODataEntity) RETURNS STRING
    IF ODataConfig.generatedKeyProperty(entity) IS NOT NULL
        AND isPlainIdentifier(entity.source) THEN
        RETURN entity.source
    END IF
    RETURN ODataSqlProvider.qid(entity.source)
END FUNCTION

#+ TRUE when name is a bare SQL identifier: a letter or underscore followed by
#+ letters, digits or underscores, so that it needs no quoting.
PRIVATE FUNCTION isPlainIdentifier(name STRING) RETURNS BOOLEAN
    DEFINE i INTEGER
    DEFINE c STRING
    IF name IS NULL OR name.getLength() == 0 THEN
        RETURN FALSE
    END IF
    # A lookup in explicit character sets, not a >= / <= range: string comparison
    # follows the locale's collation, under which an accented letter sorts inside
    # a..z.
    FOR i = 1 TO name.getLength()
        LET c = name.getCharAt(i)
        IF IDENT_FIRST.getIndexOf(c, 1) == 0
            AND (i == 1 OR IDENT_DIGITS.getIndexOf(c, 1) == 0) THEN
            RETURN FALSE
        END IF
    END FOR
    RETURN TRUE
END FUNCTION

#+ UPDATE the row addressed by keyParts, setting the non-key properties in the
#+ payload. An empty payload is a successful no-op (rowsAffected NULL): the
#+ caller has already checked that the row exists. Key properties in the payload
#+ are skipped.
PUBLIC FUNCTION updateRow(
    entity ODataTypes.T_ODataEntity,
    keyParts DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart,
    payload util.JSONObject)
    RETURNS ODataTypes.T_ODataSqlWriteResult
    DEFINE res ODataTypes.T_ODataSqlWriteResult
    DEFINE names, keyNames DYNAMIC ARRAY OF STRING
    DEFINE keyVals util.JSONObject
    DEFINE setBuf, whereBuf base.StringBuffer
    DEFINE sqlObj base.SqlHandle
    DEFINE i, n INTEGER
    DEFINE sql STRING
    DEFINE errNo, sqlCode, nativeCode INTEGER
    DEFINE stateText STRING

    CALL payloadNames(entity, payload, TRUE, names) RETURNING res.*
    IF NOT res.ok THEN
        RETURN res
    END IF
    IF names.getLength() == 0 THEN
        # nothing to set: no SQL is run (record members start at 0, not NULL, so
        # say so explicitly)
        LET res.ok = TRUE
        LET res.rowsAffected = NULL
        RETURN res
    END IF

    LET keyVals = util.JSONObject.create()
    CALL keyValues(entity, keyParts, keyNames, keyVals) RETURNING res.*
    IF NOT res.ok THEN
        RETURN res
    END IF

    LET setBuf = base.StringBuffer.create()
    FOR i = 1 TO names.getLength()
        IF i > 1 THEN
            CALL setBuf.append(", ")
        END IF
        CALL setBuf.append(
            SFMT("%1 = ?", ODataSqlProvider.qid(ODataConfig.columnFor(entity, names[i]))))
    END FOR
    LET whereBuf = whereClause(entity, keyNames)
    LET sql = SFMT("UPDATE %1 SET %2 WHERE %3",
        ODataSqlProvider.qid(entity.source), setBuf.toString(), whereBuf.toString())

    TRY
        LET sqlObj = base.SqlHandle.create()
        CALL sqlObj.prepare(sql)
        LET n = 0
        FOR i = 1 TO names.getLength()
            LET n = n + 1
            CALL bindValue(sqlObj, n, entityEdmType(entity, names[i]), payload, names[i])
        END FOR
        FOR i = 1 TO keyNames.getLength()
            LET n = n + 1
            CALL bindValue(sqlObj, n, entityEdmType(entity, keyNames[i]),
                keyVals, keyNames[i])
        END FOR
        CALL sqlObj.execute()
        LET res.rowsAffected = sqlca.sqlerrd[3]
    CATCH
        LET errNo = status
        LET sqlCode = sqlca.sqlcode
        LET nativeCode = sqlca.sqlerrd[2]
        LET stateText = SQLSTATE
        RETURN sqlFailure(errNo, sqlCode, nativeCode, stateText)
    END TRY

    LET res.ok = TRUE
    RETURN res
END FUNCTION

#+ DELETE the row addressed by keyParts.
PUBLIC FUNCTION deleteRow(
    entity ODataTypes.T_ODataEntity,
    keyParts DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart)
    RETURNS ODataTypes.T_ODataSqlWriteResult
    DEFINE res ODataTypes.T_ODataSqlWriteResult
    DEFINE keyNames DYNAMIC ARRAY OF STRING
    DEFINE keyVals util.JSONObject
    DEFINE whereBuf base.StringBuffer
    DEFINE sqlObj base.SqlHandle
    DEFINE i INTEGER
    DEFINE sql STRING
    DEFINE errNo, sqlCode, nativeCode INTEGER
    DEFINE stateText STRING

    LET keyVals = util.JSONObject.create()
    CALL keyValues(entity, keyParts, keyNames, keyVals) RETURNING res.*
    IF NOT res.ok THEN
        RETURN res
    END IF

    LET whereBuf = whereClause(entity, keyNames)
    LET sql = SFMT("DELETE FROM %1 WHERE %2",
        ODataSqlProvider.qid(entity.source), whereBuf.toString())

    TRY
        LET sqlObj = base.SqlHandle.create()
        CALL sqlObj.prepare(sql)
        FOR i = 1 TO keyNames.getLength()
            CALL bindValue(sqlObj, i, entityEdmType(entity, keyNames[i]),
                keyVals, keyNames[i])
        END FOR
        CALL sqlObj.execute()
        LET res.rowsAffected = sqlca.sqlerrd[3]
    CATCH
        LET errNo = status
        LET sqlCode = sqlca.sqlcode
        LET nativeCode = sqlca.sqlerrd[2]
        LET stateText = SQLSTATE
        RETURN sqlFailure(errNo, sqlCode, nativeCode, stateText)
    END TRY

    LET res.ok = TRUE
    RETURN res
END FUNCTION

#+ Map a database error to (HTTP status, OData code, client text). Never returns
#+ driver text: it names constraints and columns. Unique (-268, -239) and
#+ referential (-691, -692) violations are 409; NOT NULL (-391) and check (-530)
#+ violations are 400; anything else is 500. Measured on Informix, PostgreSQL,
#+ Oracle and MariaDB: -268, -691 and -692 on all four (SQLite: -268 and -530; it
#+ does not enforce foreign keys by default); -391 and -530 on Informix, PostgreSQL
#+ and Oracle. The MariaDB driver reports a NOT NULL or check violation as the
#+ generic -6372 with the server's own number in sqlerrd[2]; see classifyDriverError.
PUBLIC FUNCTION classifySqlcode(sqlCode INTEGER) RETURNS (INTEGER, STRING, STRING)
    CASE sqlCode
        WHEN -268
            RETURN 409, "Conflict", "The change violates a unique constraint"
        WHEN -239
            RETURN 409, "Conflict", "The change violates a unique constraint"
        WHEN -691
            RETURN 409, "Conflict", "The change violates a referential integrity constraint"
        WHEN -692
            RETURN 409, "Conflict", "The change violates a referential integrity constraint"
        WHEN -391
            RETURN 400, "BadRequest", "A required value is missing (the column cannot be NULL)"
        WHEN -530
            RETURN 400, "BadRequest", "The change violates a check constraint"
        OTHERWISE
            RETURN 500, "InternalError", SFMT("Database error (SQLCODE %1)", sqlCode)
    END CASE
END FUNCTION

#+ Map a SQLSTATE to (HTTP status, OData code, client text). Class 22 is the SQL
#+ standard's "data exception": the value does not fit its column (too long, out
#+ of range, malformed). That is the caller's data, so it is 400, not 500. Returns
#+ NULL for the status when the state is not class 22 (or is unknown), so the
#+ caller falls back to the SQLCODE. The state is read only after a failed
#+ statement, never to detect one.
#+
#+ Measured 2026-12: PostgreSQL reports 22001 (string too long) and 22003
#+ (out of range) under the generic SQLCODE -6372; MariaDB the same; Informix
#+ reports 22003 under -1226 / -1214 (and accepts an over-long string without
#+ an error). Oracle reports a generic state, so it is recognised by its own error
#+ number in classifyDriverError instead. SQLite accepts over-long and
#+ out-of-range values, so there is nothing to map.
PUBLIC FUNCTION classifySqlState(stateText STRING) RETURNS (INTEGER, STRING, STRING)
    IF stateText IS NOT NULL AND stateText.getLength() >= 2 THEN
        IF stateText.subString(1, 2) == "22" THEN
            RETURN 400, "BadRequest", DATA_DOES_NOT_FIT
        END IF
    END IF
    RETURN NULL, NULL, NULL
END FUNCTION

#+ The MariaDB / MySQL driver reports some integrity errors as the generic
#+ SQLCODE -6372 and leaves the server's own error number in sqlca.sqlerrd[2]
#+ (as a negative number). This maps the ones that are the client's data:
#+   1048  column cannot be null                   -> 400
#+   1364  field has no default value (omitted)     -> 400
#+   4025  CHECK constraint failed (MariaDB)        -> 400
#+   3819  CHECK constraint violated (MySQL)        -> 400
#+ The Oracle driver reports ORA-12899 (value too large for the column) and
#+ ORA-01438 (value larger than the column's precision) the same way, under a
#+ generic SQLSTATE; both are the client's data -> 400. These numbers are far from
#+ the server errors a write can provoke on MariaDB, so the two tables do not
#+ clash in practice.
#+ Anything else stays a 500, reported as the generic code.
PUBLIC FUNCTION classifyDriverError(nativeCode INTEGER) RETURNS (INTEGER, STRING, STRING)
    DEFINE n INTEGER
    IF nativeCode IS NULL THEN
        RETURN 500, "InternalError", "Database error (SQLCODE -6372)"
    END IF
    LET n = nativeCode
    IF n < 0 THEN
        LET n = -n
    END IF
    CASE n
        WHEN 1048
            RETURN 400, "BadRequest", "A required value is missing (the column cannot be NULL)"
        WHEN 1364
            RETURN 400, "BadRequest", "A required value is missing (the column cannot be NULL)"
        WHEN 4025
            RETURN 400, "BadRequest", "The change violates a check constraint"
        WHEN 3819
            RETURN 400, "BadRequest", "The change violates a check constraint"
        WHEN 12899
            RETURN 400, "BadRequest", DATA_DOES_NOT_FIT
        WHEN 1438
            RETURN 400, "BadRequest", DATA_DOES_NOT_FIT
        OTHERWISE
            RETURN 500, "InternalError", "Database error (SQLCODE -6372)"
    END CASE
END FUNCTION

# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

# The writable property names in the payload, in payload order. skipKeys drops
# key properties (an UPDATE never writes a key). A property the entity does not
# declare is a callback fault. Returns res.ok = TRUE and fills names.
PRIVATE FUNCTION payloadNames(
    entity ODataTypes.T_ODataEntity, payload util.JSONObject, skipKeys BOOLEAN,
    names DYNAMIC ARRAY OF STRING)
    RETURNS ODataTypes.T_ODataSqlWriteResult
    DEFINE res ODataTypes.T_ODataSqlWriteResult
    DEFINE prop ODataTypes.T_ODataProperty
    DEFINE found BOOLEAN
    DEFINE i INTEGER
    DEFINE name STRING

    CALL names.clear()
    FOR i = 1 TO payload.getLength()
        LET name = payload.name(i)
        CALL ODataConfig.findProperty(entity, name) RETURNING prop.*, found
        IF NOT found THEN
            RETURN failure(500, "InternalError",
                SFMT("A callback set property '%1', which entity '%2' does not declare",
                    name, entity.name), name)
        END IF
        IF skipKeys AND ODataConfig.isKeyProperty(entity, name) THEN
            CONTINUE FOR
        END IF
        LET names[names.getLength() + 1] = name
    END FOR
    LET res.ok = TRUE
    RETURN res
END FUNCTION

# Resolve the URL key into key property names (keyNames, filled) and typed
# values (keyVals, a JSONObject the caller created). A malformed key, or a value that does not fit the key's Edm type, is 400.
PRIVATE FUNCTION keyValues(
    entity ODataTypes.T_ODataEntity,
    keyParts DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart,
    keyNames DYNAMIC ARRAY OF STRING,
    keyVals util.JSONObject)
    RETURNS ODataTypes.T_ODataSqlWriteResult
    DEFINE res ODataTypes.T_ODataSqlWriteResult
    DEFINE filters DYNAMIC ARRAY OF ODataTypes.T_ODataFilter
    DEFINE ok BOOLEAN
    DEFINE err, code, msg STRING
    DEFINE i INTEGER

    CALL ODataConfig.buildKeyFilters(entity, keyParts) RETURNING filters, ok, err
    IF NOT ok THEN
        RETURN failure(400, "BadRequest", err, NULL)
    END IF
    CALL keyNames.clear()
    FOR i = 1 TO filters.getLength()
        LET keyNames[i] = filters[i].property
        CALL ODataPayload.putTyped(keyVals, filters[i].property,
            entityEdmType(entity, filters[i].property), filters[i].value)
            RETURNING code, msg
        IF code IS NOT NULL THEN
            RETURN failure(400, "BadRequest", msg, filters[i].property)
        END IF
    END FOR
    LET res.ok = TRUE
    RETURN res
END FUNCTION

# "k1 = ? AND k2 = ?" over the key columns.
PRIVATE FUNCTION whereClause(
    entity ODataTypes.T_ODataEntity, keyNames DYNAMIC ARRAY OF STRING)
    RETURNS base.StringBuffer
    DEFINE buf base.StringBuffer
    DEFINE i INTEGER
    LET buf = base.StringBuffer.create()
    FOR i = 1 TO keyNames.getLength()
        IF i > 1 THEN
            CALL buf.append(" AND ")
        END IF
        CALL buf.append(
            SFMT("%1 = ?", ODataSqlProvider.qid(ODataConfig.columnFor(entity, keyNames[i]))))
    END FOR
    RETURN buf
END FUNCTION

PRIVATE FUNCTION entityEdmType(
    entity ODataTypes.T_ODataEntity, propName STRING) RETURNS STRING
    DEFINE prop ODataTypes.T_ODataProperty
    DEFINE found BOOLEAN
    CALL ODataConfig.findProperty(entity, propName) RETURNING prop.*, found
    RETURN prop.edmType
END FUNCTION

# The number of significant digits in a decimal literal: the digits of the
# mantissa without the sign, the point and the leading zeros ("0.0120" is 3).
# A trailing exponent is ignored. NULL counts as 0.
PRIVATE FUNCTION significantDigits(text STRING) RETURNS INTEGER
    DEFINE i, n, count INTEGER
    DEFINE ch STRING
    DEFINE started BOOLEAN

    IF text IS NULL THEN
        RETURN 0
    END IF
    LET n = text.getLength()
    FOR i = 1 TO n
        LET ch = text.getCharAt(i)
        IF ch == "e" OR ch == "E" THEN
            EXIT FOR
        END IF
        IF ch >= "0" AND ch <= "9" THEN
            IF ch != "0" THEN
                LET started = TRUE
            END IF
            IF started THEN
                LET count = count + 1
            END IF
        END IF
    END FOR
    RETURN count
END FUNCTION

# Bind one canonical value (see ODataPayload) with the program type its Edm type
# implies. JSON null binds a typed NULL.
PRIVATE FUNCTION bindValue(
    sqlObj base.SqlHandle, idx INTEGER, edmType STRING,
    values util.JSONObject, name STRING)
    DEFINE iv INTEGER
    DEFINE bv BIGINT
    DEFINE fv FLOAT
    DEFINE dv DECIMAL
    DEFINE dvWide DECIMAL(32)
    DEFINE bo BOOLEAN
    DEFINE dt DATE
    DEFINE ts DATETIME YEAR TO FRACTION(5)
    DEFINE sv STRING
    DEFINE text STRING

    LET text = ODataPayload.jsonText(values, name)

    CASE edmType
        WHEN "Edm.Int16"
            LET iv = text
            CALL sqlObj.setParameter(idx, iv)
        WHEN "Edm.Int32"
            LET iv = text
            CALL sqlObj.setParameter(idx, iv)
        WHEN "Edm.Byte"
            LET iv = text
            CALL sqlObj.setParameter(idx, iv)
        WHEN "Edm.SByte"
            LET iv = text
            CALL sqlObj.setParameter(idx, iv)
        WHEN "Edm.Int64"
            LET bv = text
            CALL sqlObj.setParameter(idx, bv)
        WHEN "Edm.Single"
            LET fv = text
            CALL sqlObj.setParameter(idx, fv)
        WHEN "Edm.Double"
            LET fv = text
            CALL sqlObj.setParameter(idx, fv)
        WHEN "Edm.Decimal"
            # DECIMAL (16 digits) is the form every driver binds; the MariaDB
            # driver refuses a wider parameter ("Unsupported DEC(P>16)", -254),
            # so DECIMAL(32) is used only for a value that needs it. A value
            # with more than 16 significant digits therefore works on the
            # engines that accept the wide bind and is a 500 on MariaDB.
            IF significantDigits(text) > 16 THEN
                LET dvWide = text
                CALL sqlObj.setParameter(idx, dvWide)
            ELSE
                LET dv = text
                CALL sqlObj.setParameter(idx, dv)
            END IF
        WHEN "Edm.Boolean"
            IF text IS NULL THEN
                LET bo = NULL
            ELSE
                LET bo = (text == "true")
            END IF
            CALL sqlObj.setParameter(idx, bo)
        WHEN "Edm.Date"
            IF text IS NULL THEN
                LET dt = NULL
            ELSE
                LET dt = ODataSqlProvider.isoToDate(text)
            END IF
            CALL sqlObj.setParameter(idx, dt)
        WHEN "Edm.DateTimeOffset"
            IF text IS NULL THEN
                LET ts = NULL
            ELSE
                LET ts = datetimeText(text)
            END IF
            CALL sqlObj.setParameter(idx, ts)
        OTHERWISE
            # Edm.String, Edm.Guid, untyped
            LET sv = text
            CALL sqlObj.setParameter(idx, sv)
    END CASE
END FUNCTION

# "2020-01-01T12:00:00.1234567Z" -> "2020-01-01 12:00:00.12345": the form a
# DATETIME YEAR TO FRACTION(5) accepts (the fraction is cut to 5 digits).
PRIVATE FUNCTION datetimeText(canon STRING) RETURNS STRING
    DEFINE s STRING
    LET s = canon.subString(1, canon.getLength() - 1)
    LET s = s.subString(1, 10) || " " || s.subString(12, s.getLength())
    IF s.getLength() > 25 THEN
        LET s = s.subString(1, 25)
    END IF
    RETURN s
END FUNCTION

PRIVATE FUNCTION sqlFailure(
    errNo INTEGER, sqlCode INTEGER, nativeCode INTEGER, stateText STRING)
    RETURNS ODataTypes.T_ODataSqlWriteResult
    DEFINE httpStatus INTEGER
    DEFINE code, message STRING
    # A non-SQL fault (a conversion error while binding) has no sqlcode; report
    # its runtime status instead so it is still diagnosable.
    IF sqlCode IS NULL OR sqlCode == 0 THEN
        RETURN failure(500, "InternalError",
            SFMT("The write failed (status %1)", errNo), NULL)
    END IF
    # A data exception (SQLSTATE class 22: value too long, out of range, bad
    # format) is the client's value whatever the SQLCODE says.
    CALL classifySqlState(stateText) RETURNING httpStatus, code, message
    IF httpStatus IS NULL THEN
        IF sqlCode == -6372 THEN
            CALL classifyDriverError(nativeCode) RETURNING httpStatus, code, message
        ELSE
            CALL classifySqlcode(sqlCode) RETURNING httpStatus, code, message
        END IF
    END IF
    RETURN failure(httpStatus, code, message, NULL)
END FUNCTION

PRIVATE FUNCTION failure(
    status INTEGER, code STRING, message STRING, target STRING)
    RETURNS ODataTypes.T_ODataSqlWriteResult
    DEFINE res ODataTypes.T_ODataSqlWriteResult
    LET res.ok = FALSE
    LET res.status = status
    LET res.code = code
    LET res.message = message
    LET res.target = target
    RETURN res
END FUNCTION
