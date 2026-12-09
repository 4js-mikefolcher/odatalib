################################################################################
# ODataPayload.4gl
#
# Turns the client's JSON request body of an insert / update / replace into the
# writable PAYLOAD the rest of the write pipeline works with: a util.JSONObject
# keyed by OData property name whose values are CANONICAL and typed for the
# property's Edm type. Validation happens here, once, so the generic SQL writer
# and every callback see the same clean values.
#
# Rules (OData 4.01 Part 1, 11.4):
#   * Annotations ("@odata.type", "@odata.context", ...) are ignored; a
#     navigation binding ("Nav@odata.bind") is 501 (not supported).
#   * A property the entity does not declare is 400 (target = the property); a
#     navigation property in the body (a deep insert / update) is 501.
#   * A "readOnly" property is ignored; key properties are ignored on update /
#     replace (a key never changes) and required on create unless the database
#     generates it (ODataConfig.generatedKeyProperty).
#   * Each value must fit the property's Edm type (400, target = the property).
#     Edm types with no write support (Binary, Duration, TimeOfDay, collections,
#     complex) are 501.
#   * JSON null is accepted for any property; the database decides whether the
#     column may be NULL (a violation comes back as 400 from the SQL writer).
#   * Replace (PUT): every writable non-key property the body omits is set to
#     null, so the payload IS the full replacement representation.
#
# Canonical values: Boolean -> BOOLEAN; Byte / SByte / Int16 / Int32 -> number;
# Single / Double -> number; Int64 and Decimal -> STRING of the validated literal
# (kept exact: a JSON number passes through binary64); String / Guid / Date ->
# STRING; DateTimeOffset -> "YYYY-MM-DDTHH:MM:SS[.fff]Z" (UTC only: an offset
# other than Z / +00:00 is rejected rather than silently dropped; the form a read
# emits, "YYYY-MM-DD HH:MM:SS", is taken as UTC). A Date may carry a midnight time
# ("2020-02-29 00:00:00", as Oracle reads a DATE column); it is stored as a date.
#
# NOTE: an empty JSON string "" in a String property is bound as an empty
# string, not as NULL (OData keeps "" and null apart). What the column then holds
# is the engine's choice (PostgreSQL, MariaDB and SQLite keep it; Oracle and
# Informix store NULL), and the read path serialises an empty string as null. To refuse "" for a required column,
# reject it in a BEFORE callback.
################################################################################
PACKAGE com.fourjs.odatalib

IMPORT util
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataConfig
IMPORT FGL com.fourjs.odatalib.ODataSqlProvider

#+ Validate a client body for the entity and operation (WRITE_OP_CREATE,
#+ WRITE_OP_UPDATE or WRITE_OP_REPLACE) and build the writable payload.
PUBLIC FUNCTION validate(
    entity ODataTypes.T_ODataEntity, operation STRING, body util.JSONObject)
    RETURNS ODataTypes.T_ODataPayloadResult
    DEFINE res ODataTypes.T_ODataPayloadResult
    DEFINE out util.JSONObject
    DEFINE prop ODataTypes.T_ODataProperty
    DEFINE nav ODataTypes.T_ODataNavigation
    DEFINE found BOOLEAN
    DEFINE i INTEGER
    DEFINE name, jtype, text, code, msg, genKey STRING
    # Propagate faults to the caller's exception boundary. Lexical and
    # module-scoped: governs every line after it in this module. See the full
    # rationale on the same directive in ODataService.
    WHENEVER ANY ERROR RAISE

    IF body IS NULL THEN
        RETURN failure(400, "BadRequest", "A JSON request body is required", NULL)
    END IF

    LET out = util.JSONObject.create()
    FOR i = 1 TO body.getLength()
        LET name = body.name(i)

        # Annotations: ignored, except a navigation binding, which we cannot do.
        IF name.getIndexOf("@", 1) > 0 THEN
            IF endsWith(name, "@odata.bind") THEN
                RETURN failure(501, "NotImplemented",
                    SFMT("Navigation binding '%1' is not supported", name), name)
            END IF
            CONTINUE FOR
        END IF

        CALL ODataConfig.findProperty(entity, name) RETURNING prop.*, found
        IF NOT found THEN
            CALL ODataConfig.findNavigation(entity, name) RETURNING nav.*, found
            IF found THEN
                RETURN failure(501, "NotImplemented",
                    SFMT("Deep insert / update of navigation property '%1' is not supported",
                        name), name)
            END IF
            RETURN failure(400, "BadRequest",
                SFMT("Entity '%1' has no property '%2'", entity.name, name), name)
        END IF

        # Computed values are the server's; a key never changes after create.
        IF ODataConfig.isReadOnly(prop) THEN
            CONTINUE FOR
        END IF
        IF operation != ODataTypes.WRITE_OP_CREATE
            AND ODataConfig.isKeyProperty(entity, name) THEN
            CONTINUE FOR
        END IF

        LET jtype = body.getType(name)
        CASE jtype
            WHEN "NULL"
                CALL putNull(out, name)
                CONTINUE FOR
            WHEN "OBJECT"
                RETURN failure(400, "BadRequest",
                    SFMT("Property '%1' must be a primitive value, not an object", name),
                    name)
            WHEN "ARRAY"
                RETURN failure(400, "BadRequest",
                    SFMT("Property '%1' must be a primitive value, not an array", name),
                    name)
        END CASE

        LET msg = jsonTypeProblem(name, prop.edmType, jtype)
        IF msg IS NOT NULL THEN
            RETURN failure(400, "BadRequest", msg, name)
        END IF

        LET text = jsonText(body, name)
        CALL putTyped(out, name, prop.edmType, text) RETURNING code, msg
        IF code IS NOT NULL THEN
            RETURN failure(httpStatusOf(code), code, msg, name)
        END IF
    END FOR

    IF operation == ODataTypes.WRITE_OP_CREATE THEN
        # Every key property the client must supply has to be there.
        LET genKey = ODataConfig.generatedKeyProperty(entity)
        FOR i = 1 TO entity.properties.getLength()
            LET prop.* = entity.properties[i].*
            IF ODataConfig.isKeyProperty(entity, prop.name)
                AND NOT ODataConfig.isReadOnly(prop)
                AND NOT isGenerated(prop.name, genKey)
                AND NOT out.has(prop.name) THEN
                RETURN failure(400, "BadRequest",
                    SFMT("Key property '%1' is required", prop.name), prop.name)
            END IF
        END FOR
    END IF

    IF operation == ODataTypes.WRITE_OP_REPLACE THEN
        # PUT replaces: whatever the body leaves out becomes null.
        FOR i = 1 TO entity.properties.getLength()
            LET prop.* = entity.properties[i].*
            IF NOT ODataConfig.isReadOnly(prop)
                AND NOT ODataConfig.isKeyProperty(entity, prop.name)
                AND NOT out.has(prop.name) THEN
                CALL putNull(out, prop.name)
            END IF
        END FOR
    END IF

    LET res.ok = TRUE
    LET res.payload = out
    RETURN res
END FUNCTION

#+ Validate one value given as TEXT (its lexical form) against an Edm type and
#+ store it, canonicalised and typed, in out under name. Used for body values
#+ (after the JSON type check) and for key values taken from the URL.
#+ Returns (NULL, NULL) on success, else (code, message) where code is
#+ "BadRequest" (the value does not fit) or "NotImplemented" (the Edm type has
#+ no write support). A NULL text stores JSON null.
PUBLIC FUNCTION putTyped(
    out util.JSONObject, name STRING, edmType STRING, text STRING)
    RETURNS (STRING, STRING)
    DEFINE iv INTEGER
    DEFINE bv BIGINT
    DEFINE fv FLOAT
    DEFINE dv DECIMAL(32)
    DEFINE bo BOOLEAN
    DEFINE canon STRING

    IF text IS NULL THEN
        CALL putNull(out, name)
        RETURN NULL, NULL
    END IF

    CASE edmType
        WHEN "Edm.Int32"
            IF NOT ODataSqlProvider.isIntLiteral(text) THEN
                RETURN "BadRequest", notAText(name, "an integer")
            END IF
            TRY
                LET iv = text
            CATCH
                RETURN "BadRequest", outOfRangeText(name, "Int32")
            END TRY
            CALL out.put(name, iv)

        WHEN "Edm.Int16"
            IF NOT ODataSqlProvider.isIntLiteral(text) THEN
                RETURN "BadRequest", notAText(name, "an integer")
            END IF
            TRY
                LET iv = text
            CATCH
                RETURN "BadRequest", outOfRangeText(name, "Int16")
            END TRY
            IF iv < -32768 OR iv > 32767 THEN
                RETURN "BadRequest", outOfRangeText(name, "Int16")
            END IF
            CALL out.put(name, iv)

        WHEN "Edm.Byte"
            IF NOT ODataSqlProvider.isIntLiteral(text) THEN
                RETURN "BadRequest", notAText(name, "an integer")
            END IF
            TRY
                LET iv = text
            CATCH
                RETURN "BadRequest", outOfRangeText(name, "Byte")
            END TRY
            IF iv < 0 OR iv > 255 THEN
                RETURN "BadRequest", outOfRangeText(name, "Byte")
            END IF
            CALL out.put(name, iv)

        WHEN "Edm.SByte"
            IF NOT ODataSqlProvider.isIntLiteral(text) THEN
                RETURN "BadRequest", notAText(name, "an integer")
            END IF
            TRY
                LET iv = text
            CATCH
                RETURN "BadRequest", outOfRangeText(name, "SByte")
            END TRY
            IF iv < -128 OR iv > 127 THEN
                RETURN "BadRequest", outOfRangeText(name, "SByte")
            END IF
            CALL out.put(name, iv)

        WHEN "Edm.Int64"
            IF NOT ODataSqlProvider.isIntLiteral(text) THEN
                RETURN "BadRequest", notAText(name, "an integer")
            END IF
            TRY
                LET bv = text
            CATCH
                RETURN "BadRequest", outOfRangeText(name, "Int64")
            END TRY
            # kept as text: exact, and a JSON number would pass through binary64
            LET canon = bv
            CALL out.put(name, canon)

        WHEN "Edm.Single"
            IF NOT ODataSqlProvider.isDecimalLiteral(text) THEN
                RETURN "BadRequest", notAText(name, "a number")
            END IF
            TRY
                LET fv = text
            CATCH
                RETURN "BadRequest", outOfRangeText(name, "Single")
            END TRY
            CALL out.put(name, fv)

        WHEN "Edm.Double"
            IF NOT ODataSqlProvider.isDecimalLiteral(text) THEN
                RETURN "BadRequest", notAText(name, "a number")
            END IF
            TRY
                LET fv = text
            CATCH
                RETURN "BadRequest", outOfRangeText(name, "Double")
            END TRY
            CALL out.put(name, fv)

        WHEN "Edm.Decimal"
            IF NOT ODataSqlProvider.isDecimalLiteral(text) THEN
                RETURN "BadRequest", notAText(name, "a number")
            END IF
            TRY
                LET dv = text
            CATCH
                RETURN "BadRequest", outOfRangeText(name, "Decimal")
            END TRY
            # kept as text: exact (a JSON number would pass through binary64)
            LET canon = dv
            CALL out.put(name, canon)

        WHEN "Edm.Boolean"
            CASE text.toLowerCase()
                WHEN "true"
                    LET bo = TRUE
                WHEN "1"
                    LET bo = TRUE
                WHEN "false"
                    LET bo = FALSE
                WHEN "0"
                    LET bo = FALSE
                OTHERWISE
                    RETURN "BadRequest", notAText(name, "a boolean (true or false)")
            END CASE
            CALL out.put(name, bo)

        WHEN "Edm.Date"
            LET canon = dateOnly(text)
            IF canon IS NULL THEN
                RETURN "BadRequest", notAText(name, "a date (yyyy-mm-dd)")
            END IF
            CALL out.put(name, canon)

        WHEN "Edm.DateTimeOffset"
            CALL normaliseDateTime(text) RETURNING canon, iv
            IF canon IS NULL THEN
                IF iv == 1 THEN
                    RETURN "BadRequest", SFMT(
                        "Property '%1' has a UTC offset; send the value in UTC (suffix Z)",
                        name)
                END IF
                RETURN "BadRequest", notAText(name, "a UTC date-time (yyyy-mm-ddThh:mm:ss[.fff]Z)")
            END IF
            CALL out.put(name, canon)

        WHEN "Edm.String"
            CALL out.put(name, text)

        WHEN "Edm.Guid"
            CALL out.put(name, text)

        OTHERWISE
            IF edmType IS NULL THEN
                CALL out.put(name, text)
            ELSE
                RETURN "NotImplemented", SFMT(
                    "Property '%1' has type %2, which is not supported for writes",
                    name, edmType)
            END IF
    END CASE
    RETURN NULL, NULL
END FUNCTION

#+ The lexical text of a JSON value in obj: a JSON number as written without the
#+ ".0" the runtime pads onto an integral one, a boolean as "true" / "false",
#+ NULL for JSON null, and the string itself otherwise.
PUBLIC FUNCTION jsonText(obj util.JSONObject, name STRING) RETURNS STRING
    DEFINE jtype, text STRING
    LET jtype = obj.getType(name)
    CASE jtype
        WHEN "NULL"
            RETURN NULL
        WHEN "NUMBER"
            LET text = obj.get(name)
            IF text.getLength() > 2 AND endsWith(text, ".0") THEN
                LET text = text.subString(1, text.getLength() - 2)
            END IF
            RETURN text
        WHEN "BOOLEAN"
            IF obj.get(name) == "1" THEN
                RETURN "true"
            END IF
            RETURN "false"
        OTHERWISE
            RETURN obj.get(name)
    END CASE
END FUNCTION

# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

# Which JSON value types an Edm type accepts. Returns a problem text, or NULL
# when the JSON type is acceptable (or the Edm type is handled elsewhere).
PRIVATE FUNCTION jsonTypeProblem(
    name STRING, edmType STRING, jtype STRING) RETURNS STRING
    CASE edmType
        WHEN "Edm.Boolean"
            # true / false; a number too, because a read emits a BOOLEAN column as
            # the driver returns it (1, 1.0) and that must be accepted back. Only 0
            # and 1 pass (putTyped).
            IF jtype != "BOOLEAN" AND jtype != "NUMBER" THEN
                RETURN notAText(name, "a boolean")
            END IF
        WHEN "Edm.Byte"
            IF jtype != "NUMBER" THEN RETURN notAText(name, "a number") END IF
        WHEN "Edm.SByte"
            IF jtype != "NUMBER" THEN RETURN notAText(name, "a number") END IF
        WHEN "Edm.Int16"
            IF jtype != "NUMBER" THEN RETURN notAText(name, "a number") END IF
        WHEN "Edm.Int32"
            IF jtype != "NUMBER" THEN RETURN notAText(name, "a number") END IF
        WHEN "Edm.Single"
            IF jtype != "NUMBER" THEN RETURN notAText(name, "a number") END IF
        WHEN "Edm.Double"
            IF jtype != "NUMBER" THEN RETURN notAText(name, "a number") END IF
        WHEN "Edm.Int64"
            IF jtype != "NUMBER" AND jtype != "STRING" THEN
                RETURN notAText(name, "a number or a numeric string")
            END IF
        WHEN "Edm.Decimal"
            IF jtype != "NUMBER" AND jtype != "STRING" THEN
                RETURN notAText(name, "a number or a numeric string")
            END IF
        WHEN "Edm.String"
            IF jtype != "STRING" THEN RETURN notAText(name, "a string") END IF
        WHEN "Edm.Guid"
            IF jtype != "STRING" THEN RETURN notAText(name, "a string") END IF
        WHEN "Edm.Date"
            IF jtype != "STRING" THEN RETURN notAText(name, "a string") END IF
        WHEN "Edm.DateTimeOffset"
            IF jtype != "STRING" THEN RETURN notAText(name, "a string") END IF
        OTHERWISE
            # no write support (reported by putTyped) or untyped
    END CASE
    RETURN NULL
END FUNCTION

PRIVATE FUNCTION notAText(name STRING, want STRING) RETURNS STRING
    RETURN SFMT("Property '%1' must be %2", name, want)
END FUNCTION

PRIVATE FUNCTION outOfRangeText(name STRING, edmType STRING) RETURNS STRING
    RETURN SFMT("Property '%1' is out of range for Edm.%2", name, edmType)
END FUNCTION

PRIVATE FUNCTION httpStatusOf(code STRING) RETURNS INTEGER
    IF code == "NotImplemented" THEN
        RETURN 501
    END IF
    RETURN 400
END FUNCTION

PRIVATE FUNCTION failure(
    status INTEGER, code STRING, message STRING, target STRING)
    RETURNS ODataTypes.T_ODataPayloadResult
    DEFINE res ODataTypes.T_ODataPayloadResult
    LET res.ok = FALSE
    LET res.status = status
    LET res.code = code
    LET res.message = message
    LET res.target = target
    RETURN res
END FUNCTION

# JSON null for a property (a NULL STRING puts as null).
PRIVATE FUNCTION putNull(out util.JSONObject, name STRING)
    DEFINE nothing STRING
    LET nothing = NULL
    CALL out.put(name, nothing)
END FUNCTION

# TRUE when name is the database-generated key (genKey may be NULL: none).
PRIVATE FUNCTION isGenerated(name STRING, genKey STRING) RETURNS BOOLEAN
    IF genKey IS NULL THEN
        RETURN FALSE
    END IF
    RETURN name == genKey
END FUNCTION

PRIVATE FUNCTION endsWith(s STRING, suffix STRING) RETURNS BOOLEAN
    IF s.getLength() < suffix.getLength() THEN
        RETURN FALSE
    END IF
    RETURN s.subString(s.getLength() - suffix.getLength() + 1, s.getLength())
        == suffix
END FUNCTION

# "yyyy-mm-dd" that is also a real calendar date (2021-02-30 is not).
PRIVATE FUNCTION validDate(s STRING) RETURNS BOOLEAN
    DEFINE dt DATE
    DEFINE yy, mm, dd INTEGER
    IF NOT ODataSqlProvider.isIsoDate(s) THEN
        RETURN FALSE
    END IF
    LET yy = s.subString(1, 4)
    LET mm = s.subString(6, 7)
    LET dd = s.subString(9, 10)
    IF mm < 1 OR mm > 12 OR dd < 1 OR dd > 31 OR yy < 1 THEN
        RETURN FALSE
    END IF
    TRY
        LET dt = MDY(mm, dd, yy)
    CATCH
        RETURN FALSE
    END TRY
    IF dt IS NULL THEN
        RETURN FALSE
    END IF
    # MDY may roll an impossible day over into the next month; the round trip
    # catches that.
    RETURN YEAR(dt) == yy AND MONTH(dt) == mm AND DAY(dt) == dd
END FUNCTION

# The date of an Edm.Date value: "yyyy-mm-dd", or that followed by a midnight
# time ("2020-02-29 00:00:00", "2020-02-29T00:00:00.000"). The second form is how
# the Oracle driver returns a DATE column on read, so a client can send back what
# it received. A time other than midnight is refused rather than dropped.
# Returns NULL when the value is not a date.
PRIVATE FUNCTION dateOnly(text STRING) RETURNS STRING
    DEFINE s, rest STRING
    DEFINE i INTEGER
    LET s = text.trim()
    IF validDate(s) THEN
        RETURN s
    END IF
    IF s.getLength() < 19 THEN
        RETURN NULL
    END IF
    IF s.getCharAt(11) != " " AND s.getCharAt(11) != "T" THEN
        RETURN NULL
    END IF
    IF NOT validDate(s.subString(1, 10)) THEN
        RETURN NULL
    END IF
    LET rest = s.subString(12, s.getLength())
    IF rest.subString(1, 8) != "00:00:00" THEN
        RETURN NULL
    END IF
    IF rest.getLength() > 8 THEN
        # only a zero fraction: ".0", ".000", ...
        IF rest.getCharAt(9) != "." OR rest.getLength() < 10 THEN
            RETURN NULL
        END IF
        FOR i = 10 TO rest.getLength()
            IF rest.getCharAt(i) != "0" THEN
                RETURN NULL
            END IF
        END FOR
    END IF
    RETURN s.subString(1, 10)
END FUNCTION

# Parse an ISO 8601 date-time and return (canonical, 0): the UTC form
# "yyyy-mm-ddThh:mm:ss[.f...]Z". The offset may be omitted and a space may stand
# for the T (the form a read emits); both are taken as UTC. On failure returns
# (NULL, 1) when the cause is a non-UTC offset and (NULL, 2) for anything else.
PRIVATE FUNCTION normaliseDateTime(text STRING) RETURNS (STRING, INTEGER)
    DEFINE s, frac, canon STRING
    DEFINE n, i, dot INTEGER
    DEFINE c STRING

    LET s = text.trim()
    LET n = s.getLength()
    IF n < 19 THEN
        RETURN NULL, 2
    END IF

    # offset: Z / +00:00 / -00:00 are UTC; any other offset is refused
    IF s.getCharAt(n) == "Z" OR s.getCharAt(n) == "z" THEN
        LET s = s.subString(1, n - 1)
    ELSE
        IF n >= 25 AND (s.getCharAt(n - 5) == "+" OR s.getCharAt(n - 5) == "-")
            AND s.getCharAt(n - 2) == ":" THEN
            IF s.subString(n - 4, n) == "00:00" THEN
                LET s = s.subString(1, n - 6)
            ELSE
                RETURN NULL, 1
            END IF
        END IF
    END IF
    LET n = s.getLength()
    IF n < 19 THEN
        RETURN NULL, 2
    END IF

    # yyyy-mm-ddThh:mm:ss. A space is accepted for the T: that is how a read
    # emits a DateTimeOffset ("2020-01-01 10:00:00"), so a client can send back
    # what it received. It is taken as UTC, like the Z form.
    IF s.getCharAt(11) != "T" AND s.getCharAt(11) != "t"
        AND s.getCharAt(11) != " " THEN
        RETURN NULL, 2
    END IF
    IF s.getCharAt(14) != ":" OR s.getCharAt(17) != ":" THEN
        RETURN NULL, 2
    END IF
    IF NOT validDate(s.subString(1, 10)) THEN
        RETURN NULL, 2
    END IF
    FOR i = 12 TO 19
        IF i == 14 OR i == 17 THEN
            CONTINUE FOR
        END IF
        LET c = s.getCharAt(i)
        IF c < "0" OR c > "9" THEN
            RETURN NULL, 2
        END IF
    END FOR
    IF s.subString(12, 13) > "23" OR s.subString(15, 16) > "59"
        OR s.subString(18, 19) > "59" THEN
        RETURN NULL, 2
    END IF

    # optional fraction: 1..9 digits. (An empty string is NULL in BDL and NULL
    # poisons a concatenation, so the fraction is appended only when present.)
    IF n > 19 THEN
        LET dot = 20
        IF s.getCharAt(dot) != "." OR n < 21 OR n > 29 THEN
            RETURN NULL, 2
        END IF
        FOR i = 21 TO n
            LET c = s.getCharAt(i)
            IF c < "0" OR c > "9" THEN
                RETURN NULL, 2
            END IF
        END FOR
        LET frac = s.subString(20, n)
    END IF

    LET canon = s.subString(1, 10) || "T" || s.subString(12, 19)
    IF n > 19 THEN
        LET canon = canon || frac
    END IF
    RETURN canon || "Z", 0
END FUNCTION
