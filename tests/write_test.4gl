################################################################################
# write_test.4gl
#
# Assert-based tests for the OData write path: payload validation (ODataPayload),
# the generic SQL writer (ODataSqlWriter) and the whole pipeline with its hooks
# (ODataWrite.execute): insert / update / replace / delete, the 405 / 412 / 404 /
# 409 / 400 answers, transactions, and the three hook phases including an EXECUTE
# hook that OVERRIDES the generic write.
#
# Self-contained by default: an in-memory SQLite database with scratch tables, no
# external server, so it runs in CI (`make test`).
#
# It can also run against a LIVE engine, to check the typed binds, the generated
# key and the SQLCODE mapping on that driver. Name a database that FGLPROFILE
# maps (the same files the portability suite uses):
#
#   ODATA_WRITE_DB     the database name to CONNECT TO (default: in-memory SQLite)
#   ODATA_WRITE_CONFIG the config file (default ../tests/write.odata)
#   ODATA_WRITE_QUOTE  the identifierQuote for the quoted-identifier test. Default:
#                      a backtick (SQLite, MariaDB). Use a double quote on PostgreSQL
#                      (with ifxemul.dblquotes = false) and on Informix (with
#                      DELIMIDENT=y), and "none" to skip the test on an engine whose
#                      quoted names are case-sensitive, such as Oracle, where the
#                      lower-case scratch tables do not match
#
#   FGLPROFILE=/opt/fourjs/dbfiles/fglprofile.pgs ODATA_WRITE_DB=northwind \
#     FGLGUI=0 fglrun write_test.42m
#
# On a live database the test creates the scratch tables odw_items, odw_codes
# and odw_lines (dropping leftovers of an earlier run first), writes only to
# those, and drops them at the end. It never touches any other table.
#
# Exits non-zero if any check fails. The HTTP layer (ODataService) is covered at
# the GAS level by tests/gas_write_test.sh; everything below it is covered here.
################################################################################
IMPORT util
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataConfig
IMPORT FGL com.fourjs.odatalib.ODataProvider
IMPORT FGL com.fourjs.odatalib.ODataPayload
IMPORT FGL com.fourjs.odatalib.ODataSqlWriter
IMPORT FGL com.fourjs.odatalib.ODataWrite
IMPORT FGL WriteTestRules

DEFINE m_pass, m_fail INTEGER

MAIN
    DEFINE cfg, db STRING

    LET db = fgl_getenv("ODATA_WRITE_DB")
    IF db IS NULL OR db.getLength() == 0 THEN
        LET db = ":memory:+driver='dbmsqt'"
    END IF
    TRY
        CONNECT TO db
    CATCH
        DISPLAY SFMT("FATAL: CONNECT TO %1 failed: %2 %3",
            db, sqlca.sqlcode, SQLERRMESSAGE)
        EXIT PROGRAM 3
    END TRY
    DISPLAY SFMT("==== write tests on %1 ====", db)
    CALL dropTables()
    CALL createTables()
    LET cfg = fgl_getenv("ODATA_WRITE_CONFIG")
    IF cfg IS NULL OR cfg.getLength() == 0 THEN
        LET cfg = "../tests/write.odata"
    END IF
    IF NOT ODataConfig.loadConfigFromFile(cfg) THEN
        DISPLAY "FATAL: could not load the test config ", cfg
        EXIT PROGRAM 2
    END IF

    CALL testPayload()
    CALL testPayloadTypes()
    CALL testSqlWriter()
    CALL testIntegrity()
    CALL testPipelineBasics()
    CALL testPipelineGates()
    CALL testPipelineHooks()
    CALL testPipelineOverride()
    CALL testPipelineFunctionEntity()
    CALL testQuotedIdentifiers()

    CALL dropTables()
    DISPLAY ""
    DISPLAY SFMT("==== write tests: %1 passed, %2 failed ====", m_pass, m_fail)
    IF m_fail > 0 THEN
        EXIT PROGRAM 1
    END IF
END MAIN

#+ Drop the scratch tables if they exist (a leftover of an interrupted run, or
#+ the end of this one). Nothing but the three odw_ tables is ever dropped.
FUNCTION dropTables()
    TRY
        DROP TABLE odw_kids
    CATCH
        # not there
    END TRY
    TRY
        DROP TABLE odw_parents
    CATCH
        # not there
    END TRY
    TRY
        DROP TABLE odw_items
    CATCH
        # not there
    END TRY
    TRY
        DROP TABLE odw_codes
    CATCH
        # not there
    END TRY
    TRY
        DROP TABLE odw_lines
    CATCH
        # not there
    END TRY
END FUNCTION

FUNCTION createTables()
    CREATE TABLE odw_items (
        id SERIAL,
        code VARCHAR(20) NOT NULL UNIQUE,
        qty INTEGER,
        price DECIMAL(10,2),
        wide DECIMAL(24,4),
        made DATE,
        active BOOLEAN,
        note VARCHAR(50),
        stamp DATETIME YEAR TO SECOND,
        computed VARCHAR(30),
        bindata VARCHAR(10)
    )
    CREATE TABLE odw_codes (
        code VARCHAR(10) NOT NULL,
        label VARCHAR(30),
        PRIMARY KEY (code)
    )
    CREATE TABLE odw_lines (
        orderno INTEGER NOT NULL,
        linenr INTEGER NOT NULL,
        qty INTEGER,
        PRIMARY KEY (orderno, linenr)
    )
    CREATE TABLE odw_parents (
        id INTEGER NOT NULL,
        name VARCHAR(20),
        PRIMARY KEY (id)
    )
    CREATE TABLE odw_kids (
        id INTEGER NOT NULL,
        parentid INTEGER,
        qty INTEGER,
        PRIMARY KEY (id),
        FOREIGN KEY (parentid) REFERENCES odw_parents (id),
        CHECK (qty >= 0)
    )
END FUNCTION

# ---------------------------------------------------------------------------
# Integrity violations: the SQLCODE the driver reports is mapped to a status
# ---------------------------------------------------------------------------

FUNCTION testIntegrity()
    DEFINE parents, kids ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE sw ODataTypes.T_ODataSqlWriteResult
    DEFINE keys DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart
    DEFINE enforced BOOLEAN

    CALL ODataConfig.findEntity("Parents") RETURNING parents.*, found
    CALL ODataConfig.findEntity("Kids") RETURNING kids.*, found

    LET sw = insertRow(parents, payloadOf(parents, ODataTypes.WRITE_OP_CREATE,
        "{'Id':1,'Name':'P1'}"))
    CALL checkTrue("parent insert ok", sw.ok)
    LET sw = insertRow(kids, payloadOf(kids, ODataTypes.WRITE_OP_CREATE,
        "{'Id':10,'ParentId':1,'Qty':5}"))
    CALL checkTrue("child insert ok", sw.ok)

    # a missing parent. SQLite does not enforce foreign keys unless asked to, so
    # when this insert succeeds the foreign-key checks are skipped (and said so).
    LET sw = insertRow(kids, payloadOf(kids, ODataTypes.WRITE_OP_CREATE,
        "{'Id':11,'ParentId':999,'Qty':5}"))
    LET enforced = NOT sw.ok
    IF NOT enforced THEN
        DISPLAY "  (this engine does not enforce foreign keys: those checks are skipped)"
    END IF
    LET keys[1].name = "Id"
    IF enforced THEN
        CALL checkInt("insert with a missing parent is 409", sw.status, 409)
        CALL checkStr("...code Conflict", sw.code, "Conflict")

        # a child row left without its parent
        LET keys[1].value = "1"
        LET sw = deleteRow(parents, keys)
        CALL checkInt("delete of a parent with children is 409", sw.status, 409)

        # an update that points at a missing parent
        LET keys[1].value = "10"
        LET sw = updateRow(kids, keys, payloadOf(kids, ODataTypes.WRITE_OP_UPDATE, "{'ParentId':999}"))
        CALL checkInt("update to a missing parent is 409", sw.status, 409)
    END IF
    LET keys[1].value = "10"

    # a CHECK constraint
    LET sw = insertRow(kids, payloadOf(kids, ODataTypes.WRITE_OP_CREATE,
        "{'Id':12,'ParentId':1,'Qty':-1}"))
    CALL checkInt("check violation on insert is 400", sw.status, 400)
    LET sw = updateRow(kids, keys, payloadOf(kids, ODataTypes.WRITE_OP_UPDATE, "{'Qty':-5}"))
    CALL checkInt("check violation on update is 400", sw.status, 400)

    CALL cleanAll()
END FUNCTION

# Diagnostic for a failed write: which status / message the engine produced.
FUNCTION showIf(sw ODataTypes.T_ODataSqlWriteResult)
    IF NOT sw.ok THEN
        DISPLAY SFMT("  (write refused: %1 %2 - %3)", sw.status, sw.code, sw.message)
    ELSE
        DISPLAY "  (write succeeded)"
    END IF
END FUNCTION

# ---------------------------------------------------------------------------
# ODataPayload.validate
# ---------------------------------------------------------------------------

FUNCTION testPayload()
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE pr ODataTypes.T_ODataPayloadResult

    CALL ODataConfig.findEntity("Items") RETURNING ent.*, found

    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, "{'Code':'A1','Qty':5}")
    CALL checkTrue("create: minimal body is ok", pr.ok)
    CALL checkInt("create: two properties kept", pr.payload.getLength(), 2)
    CALL checkStr("create: Code value", pr.payload.get("Code"), "A1")
    CALL checkInt("create: Qty is a number", pr.payload.get("Qty"), 5)
    CALL checkStr("create: Qty stays a JSON number", pr.payload.getType("Qty"), "NUMBER")

    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE,
        "{'@odata.type':'#WT.Item','@odata.context':'x','Code':'A'}")
    CALL checkTrue("annotations are ignored", pr.ok AND pr.payload.getLength() == 1)

    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, "{'Code':'A','Parts@odata.bind':['Lines(1)']}")
    CALL checkTrue("@odata.bind is refused", NOT pr.ok)
    CALL checkInt("@odata.bind is 501", pr.status, 501)

    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, "{'Code':'A','Parts':[{'Qty':1}]}")
    CALL checkInt("deep insert is 501", pr.status, 501)
    CALL checkStr("deep insert names the navigation property", pr.target, "Parts")

    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, "{'Code':'A','Nme':'typo'}")
    CALL checkInt("unknown property is 400", pr.status, 400)
    CALL checkStr("unknown property is the target", pr.target, "Nme")
    CALL checkStr("unknown property code", pr.code, "BadRequest")

    # readOnly (ID, Computed) is ignored, not rejected
    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE,
        "{'ID':99,'Computed':'x','Code':'A'}")
    CALL checkTrue("readOnly values are ignored", pr.ok AND pr.payload.getLength() == 1)
    CALL checkTrue("readOnly ID not in the payload", NOT pr.payload.has("ID"))

    # PATCH of an entity with a string key: the key in the body is ignored
    CALL ODataConfig.findEntity("Codes") RETURNING ent.*, found
    LET pr = validate(ent, ODataTypes.WRITE_OP_UPDATE, "{'Code':'ZZ','Label':'L'}")
    CALL checkTrue("update ignores the key", pr.ok AND pr.payload.getLength() == 1)
    CALL checkTrue("update keeps the label", pr.payload.has("Label"))

    # a key the client must supply is required on create
    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, "{'Label':'only a label'}")
    CALL checkInt("missing client-supplied key is 400", pr.status, 400)
    CALL checkStr("missing key is the target", pr.target, "Code")
    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, "{'Code':'K1','Label':'x'}")
    CALL checkTrue("key supplied on create is ok", pr.ok)

    CALL ODataConfig.findEntity("Items") RETURNING ent.*, found
    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, "{'Qty':1}")
    CALL checkTrue("a database-generated key is not required", pr.ok)

    # JSON null is accepted for any property
    LET pr = validate(ent, ODataTypes.WRITE_OP_UPDATE, "{'Qty':null,'Note':null}")
    CALL checkTrue("null is accepted", pr.ok AND pr.payload.getLength() == 2)
    CALL checkStr("null stays JSON null", pr.payload.getType("Qty"), "NULL")

    # PUT: omitted writable non-key properties become null
    LET pr = validate(ent, ODataTypes.WRITE_OP_REPLACE, "{'Code':'R'}")
    CALL checkTrue("replace is ok", pr.ok)
    CALL checkTrue("replace nulls Qty", pr.payload.has("Qty") AND pr.payload.getType("Qty") == "NULL")
    CALL checkTrue("replace nulls Note", pr.payload.has("Note"))
    CALL checkTrue("replace does not touch the key", NOT pr.payload.has("ID"))
    CALL checkTrue("replace does not touch readOnly", NOT pr.payload.has("Computed"))

    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, NULL)
    CALL checkInt("no body is 400", pr.status, 400)
END FUNCTION

FUNCTION testPayloadTypes()
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN

    CALL ODataConfig.findEntity("Items") RETURNING ent.*, found

    CALL expectBad(ent, "Qty as a string", "{'Qty':'abc'}", "Qty")
    CALL expectBad(ent, "Qty fractional", "{'Qty':5.5}", "Qty")
    CALL expectBad(ent, "Qty out of Int32 range", "{'Qty':3000000000}", "Qty")
    CALL expectBad(ent, "Code as a number", "{'Code':12}", "Code")
    CALL expectBad(ent, "Active as a string", "{'Active':'yes'}", "Active")
    CALL expectBad(ent, "Made not ISO", "{'Made':'20200101'}", "Made")
    CALL expectBad(ent, "Made not a real date", "{'Made':'2021-02-30'}", "Made")
    CALL expectBad(ent, "Note as an object", "{'Note':{'a':1}}", "Note")
    CALL expectBad(ent, "Note as an array", "{'Note':[1]}", "Note")
    CALL expectBad(ent, "Price not numeric", "{'Price':'12abc'}", "Price")
    CALL expectBad(ent, "Stamp with a non-UTC offset", "{'Stamp':'2020-01-01T10:00:00+02:00'}", "Stamp")
    CALL expectBad(ent, "Stamp not ISO", "{'Stamp':'yesterday'}", "Stamp")
    CALL expectBad(ent, "Stamp bad hour", "{'Stamp':'2020-01-01T25:00:00Z'}", "Stamp")

    CALL expectGood(ent, "Qty negative", "{'Qty':-3}", "Qty", "-3")
    CALL expectGood(ent, "Qty integral float", "{'Qty':7.0}", "Qty", "7")
    CALL expectGood(ent, "Active true", "{'Active':true}", "Active", "true")
    CALL expectGood(ent, "Price from a number", "{'Price':12.5}", "Price", "12.5")
    CALL expectGood(ent, "Price from a string stays exact", "{'Price':'1234567890123.45'}", "Price", "1234567890123.45")
    CALL expectGood(ent, "Made ok", "{'Made':'2020-02-29'}", "Made", "2020-02-29")
    CALL expectGood(ent, "Stamp Z", "{'Stamp':'2020-01-01T10:00:00Z'}", "Stamp", "2020-01-01T10:00:00Z")
    CALL expectGood(ent, "Stamp +00:00 canonicalised", "{'Stamp':'2020-01-01T10:00:00+00:00'}", "Stamp", "2020-01-01T10:00:00Z")
    # the forms a read emits must be accepted back, so GET then PUT works
    CALL expectGood(ent, "Stamp as a read emits it (space, no Z)", "{'Stamp':'2020-01-01 10:00:00'}", "Stamp", "2020-01-01T10:00:00Z")
    CALL expectGood(ent, "Stamp as a read emits it, with a fraction", "{'Stamp':'2020-01-01 10:00:00.250'}", "Stamp", "2020-01-01T10:00:00.250Z")
    CALL expectGood(ent, "Stamp with no offset", "{'Stamp':'2020-01-01T10:00:00'}", "Stamp", "2020-01-01T10:00:00Z")
    CALL expectBad(ent, "Stamp space form with a bad hour", "{'Stamp':'2020-01-01 25:00:00'}", "Stamp")
    CALL expectGood(ent, "Made as Oracle reads it (midnight time)", "{'Made':'2020-02-29 00:00:00'}", "Made", "2020-02-29")
    CALL expectGood(ent, "Made with a midnight T time", "{'Made':'2020-02-29T00:00:00.000'}", "Made", "2020-02-29")
    CALL expectBad(ent, "Made with a real time is refused, not dropped", "{'Made':'2020-02-29 10:30:00'}", "Made")
    CALL expectBad(ent, "Made midnight with a non-zero fraction", "{'Made':'2020-02-29 00:00:00.5'}", "Made")
    CALL expectBad(ent, "Made time form on an impossible date", "{'Made':'2021-02-30 00:00:00'}", "Made")
    CALL expectGood(ent, "Active as a read emits it (1.0)", "{'Active':1.0}", "Active", "true")
    CALL expectGood(ent, "Active as a read emits it (1)", "{'Active':1}", "Active", "true")
    CALL expectGood(ent, "Active 0", "{'Active':0}", "Active", "false")
    CALL expectBad(ent, "Active as the number 2", "{'Active':2}", "Active")
    CALL expectGood(ent, "Stamp with a fraction", "{'Stamp':'2020-01-01T10:00:00.1234567Z'}", "Stamp", "2020-01-01T10:00:00.1234567Z")

    # an Edm type with no write support is 501, not a silent drop
    LET found = TRUE
    CALL expectStatus(ent, "Binary property is 501", "{'Blob':'AAAA'}", 501)
END FUNCTION

# ---------------------------------------------------------------------------
# ODataSqlWriter (generic INSERT / UPDATE / DELETE)
# ---------------------------------------------------------------------------

FUNCTION testSqlWriter()
    DEFINE ent, codes, lines ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE sw ODataTypes.T_ODataSqlWriteResult
    DEFINE keys DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart
    DEFINE row util.JSONObject
    DEFINE pr ODataTypes.T_ODataPayloadResult
    DEFINE st INTEGER
    DEFINE cd, msg, stampText, madeText, activeText, wideText STRING

    CALL ODataConfig.findEntity("Items") RETURNING ent.*, found
    CALL ODataConfig.findEntity("Codes") RETURNING codes.*, found
    CALL ODataConfig.findEntity("Lines") RETURNING lines.*, found

    # INSERT, with every Edm type, and the generated key
    LET sw = insertRow(ent, payloadOf(ent, ODataTypes.WRITE_OP_CREATE,
        "{'Code':'W1','Qty':5,'Price':12.5,'Made':'2020-02-29','Active':true,'Note':'n','Stamp':'2020-01-02T03:04:05Z'}"))
    IF NOT sw.ok THEN
        DISPLAY SFMT("  (insert failed: %1 %2 - %3)", sw.status, sw.code, sw.message)
    END IF
    CALL checkTrue("insert ok", sw.ok)
    CALL checkInt("insert affected one row", sw.rowsAffected, 1)
    CALL checkTrue("insert reports the generated key", sw.generatedKey IS NOT NULL AND sw.generatedKey > 0)

    LET keys[1].name = "ID"
    LET keys[1].value = sw.generatedKey
    LET row = fetchOne(ent, keys)
    CALL checkStr("round trip: Code", row.get("Code"), "W1")
    CALL checkInt("round trip: Qty", row.get("Qty"), 5)
    CALL checkStr("round trip: Price", row.get("Price"), "12.5")
    # Oracle's driver returns a DATE column as DATETIME YEAR TO SECOND, so the
    # text can carry "00:00:00"; the date part is what is checked (see README).
    LET madeText = row.get("Made")
    CALL checkStr("round trip: Made", madeText.subString(1, 10), "2020-02-29")
    # a BOOLEAN column comes back as 1, 1.0 (MariaDB) or true, as the read path
    # emits the driver's value unchanged
    LET activeText = row.get("Active")
    CALL checkTrue("round trip: Active", activeText == "1" OR activeText == "1.0"
        OR activeText == "true")
    LET stampText = row.get("Stamp")
    CALL checkTrue("round trip: Stamp keeps date and time",
        stampText.getIndexOf("2020-01-02", 1) == 1 AND stampText.getIndexOf("03:04:05", 1) > 0)

    # GET then PUT: the entity exactly as the read path emits it (a space in the
    # DateTimeOffset, a time on an Oracle DATE, 1 / 1.0 for a BOOLEAN) must be
    # accepted back as a PUT body, whatever the engine.
    LET pr = ODataPayload.validate(ent, ODataTypes.WRITE_OP_REPLACE, row)
    IF NOT pr.ok THEN
        DISPLAY SFMT("  (read output refused as a PUT body: %1 - %2)", pr.target, pr.message)
    END IF
    CALL checkTrue("a read's output is accepted back as a PUT body", pr.ok)

    # A decimal with more than 16 significant digits is bound wide (DECIMAL(32)).
    # The MariaDB driver refuses that bind, so there it is the documented 500.
    LET sw = insertRow(ent, payloadOf(ent, ODataTypes.WRITE_OP_CREATE,
        "{'Code':'WIDE','Wide':'12345678901234567890.1234'}"))
    IF sw.ok THEN
        LET wideText = wideValue("WIDE")
        DISPLAY SFMT("  (wide decimal stored as %1)", wideText)
        # the server engines keep every digit; SQLite (the default run) stores a
        # number as a double, so only its first 14 digits can be asserted there
        IF fgl_getenv("ODATA_WRITE_DB") IS NULL OR fgl_getenv("ODATA_WRITE_DB").getLength() == 0 THEN
            CALL checkStr("wide decimal keeps its leading digits (SQLite stores a double)",
                wideText.subString(1, 14), "12345678901234")
        ELSE
            CALL checkStr("wide decimal is stored exactly", wideText, "12345678901234567890.1234")
        END IF
    ELSE
        DISPLAY SFMT("  (wide decimal refused: %1 - %2)", sw.status, sw.message)
        CALL checkTrue("wide decimal is refused only as the documented driver limit",
            sw.message == "Database error (SQLCODE -254)")
    END IF

    # UPDATE: only the properties given change; the key is never written
    LET sw = updateRow(ent, keys, payloadOf(ent, ODataTypes.WRITE_OP_UPDATE, "{'Qty':6,'ID':999}"))
    CALL checkTrue("update ok", sw.ok)
    CALL checkInt("update affected one row", sw.rowsAffected, 1)
    LET row = fetchOne(ent, keys)
    CALL checkInt("update changed Qty", row.get("Qty"), 6)
    CALL checkStr("update left Code alone", row.get("Code"), "W1")
    CALL checkStr("update left the key alone", ODataPayload.jsonText(row, "ID"), keys[1].value)

    # an update with nothing to set is a no-op, not an error
    LET sw = updateRow(ent, keys, payloadOf(ent, ODataTypes.WRITE_OP_UPDATE, "{}"))
    CALL checkTrue("empty update is ok", sw.ok)
    CALL checkTrue("empty update ran no SQL", sw.rowsAffected IS NULL)

    # NULL write
    LET sw = updateRow(ent, keys, payloadOf(ent, ODataTypes.WRITE_OP_UPDATE, "{'Note':null,'Made':null}"))
    CALL checkTrue("update to NULL ok", sw.ok)
    LET row = fetchOne(ent, keys)
    CALL checkTrue("Note is NULL", row.get("Note") IS NULL)
    CALL checkTrue("Made is NULL", row.get("Made") IS NULL)

    # errors map to HTTP statuses, never to driver text
    LET sw = insertRow(ent, payloadOf(ent, ODataTypes.WRITE_OP_CREATE, "{'Code':'W1'}"))
    CALL checkTrue("duplicate insert fails", NOT sw.ok)
    CALL checkInt("unique violation is 409", sw.status, 409)
    CALL checkStr("unique violation code", sw.code, "Conflict")
    CALL checkTrue("no driver text leaks", sw.message.getIndexOf("odw_items", 1) == 0
        AND sw.message.getIndexOf("UNIQUE", 1) == 0)

    LET sw = insertRow(ent, payloadOf(ent, ODataTypes.WRITE_OP_CREATE, "{'Qty':1}"))
    CALL checkInt("NOT NULL violation is 400", sw.status, 400)

    LET sw = insertRow(ent, payloadOf(ent, ODataTypes.WRITE_OP_CREATE, "{}"))
    CALL checkInt("insert with no property is 400", sw.status, 400)

    # a callback that sets an undeclared property is a server fault, not a drop
    LET sw = insertRow(ent, jsonOf("{'Code':'W9','Bogus':1}"))
    CALL checkInt("undeclared property is 500", sw.status, 500)
    CALL checkStr("undeclared property is the target", sw.target, "Bogus")

    # a missing row is not an error at this layer
    LET keys[1].value = "424242"
    LET sw = updateRow(ent, keys, payloadOf(ent, ODataTypes.WRITE_OP_UPDATE, "{'Qty':1}"))
    CALL checkTrue("update of a missing row is not a SQL error", sw.ok)
    CALL checkInt("update of a missing row affects none", sw.rowsAffected, 0)

    # a bad key literal is 400
    LET keys[1].value = "abc"
    LET sw = deleteRow(ent, keys)
    CALL checkInt("a non-numeric Int32 key is 400", sw.status, 400)

    # DELETE
    LET keys[1].value = fetchId("W1")
    LET sw = deleteRow(ent, keys)
    CALL checkTrue("delete ok", sw.ok)
    CALL checkInt("delete affected one row", sw.rowsAffected, 1)
    CALL checkInt("row is gone", countRows("odw_items", "code = 'W1'"), 0)

    # string key and composite key
    CALL keys.clear()
    LET sw = insertRow(codes, payloadOf(codes, ODataTypes.WRITE_OP_CREATE, "{'Code':'C1','Label':'one'}"))
    CALL checkTrue("insert with a string key", sw.ok)
    CALL checkTrue("no generated key for a client-supplied key", ODataConfig.generatedKeyProperty(codes) IS NULL)
    LET keys[1].name = ""
    LET keys[1].value = "C1"
    LET sw = updateRow(codes, keys, payloadOf(codes, ODataTypes.WRITE_OP_UPDATE, "{'Label':'uno'}"))
    CALL checkInt("update by a string key", sw.rowsAffected, 1)

    LET sw = insertRow(lines, payloadOf(lines, ODataTypes.WRITE_OP_CREATE, "{'OrderNo':10,'LineNo':1,'Qty':3}"))
    CALL checkTrue("insert with a composite key", sw.ok)
    CALL keys.clear()
    LET keys[1].name = "OrderNo"
    LET keys[1].value = "10"
    LET keys[2].name = "LineNo"
    LET keys[2].value = "1"
    LET sw = updateRow(lines, keys, payloadOf(lines, ODataTypes.WRITE_OP_UPDATE, "{'Qty':4}"))
    CALL checkInt("update by a composite key", sw.rowsAffected, 1)
    LET sw = deleteRow(lines, keys)
    CALL checkInt("delete by a composite key", sw.rowsAffected, 1)

    # a quote in a string key is just a value, never SQL
    CALL keys.clear()
    LET keys[1].name = ""
    LET keys[1].value = "x' OR '1'='1"
    LET sw = deleteRow(codes, keys)
    CALL checkTrue("an injection attempt is only a value", sw.ok)
    CALL checkInt("...which matches nothing", sw.rowsAffected, 0)
    CALL checkInt("the other row survives", countRows("odw_codes", "code = 'C1'"), 1)

    CALL classifySqlcode(-268) RETURNING st, cd, msg
    CALL checkInt("classify -268", st, 409)
    CALL classifySqlcode(-391) RETURNING st, cd, msg
    CALL checkInt("classify -391", st, 400)
    CALL classifySqlcode(-691) RETURNING st, cd, msg
    CALL checkInt("classify -691", st, 409)
    CALL classifySqlcode(-530) RETURNING st, cd, msg
    CALL checkInt("classify -530", st, 400)
    CALL classifySqlcode(-999) RETURNING st, cd, msg
    CALL checkInt("classify an unknown sqlcode", st, 500)
    CALL checkTrue("unknown sqlcode names the code only", msg == "Database error (SQLCODE -999)")

    # the MariaDB driver's generic -6372 carries the server's number in sqlerrd[2]
    CALL classifyDriverError(-1364) RETURNING st, cd, msg
    CALL checkInt("driver error 1364 (no default) is 400", st, 400)
    CALL classifyDriverError(1048) RETURNING st, cd, msg
    CALL checkInt("driver error 1048 (null) is 400, sign ignored", st, 400)
    CALL classifyDriverError(-4025) RETURNING st, cd, msg
    CALL checkInt("driver error 4025 (check) is 400", st, 400)
    CALL classifyDriverError(-9999) RETURNING st, cd, msg
    CALL checkInt("an unknown driver error is 500", st, 500)
    CALL checkTrue("...naming the generic code only", msg == "Database error (SQLCODE -6372)")
    CALL classifyDriverError(NULL) RETURNING st, cd, msg
    CALL checkInt("a missing driver error number is 500", st, 500)
    CALL classifyDriverError(-12899) RETURNING st, cd, msg
    CALL checkInt("driver error 12899 (Oracle: too large) is 400", st, 400)
    CALL classifyDriverError(-1438) RETURNING st, cd, msg
    CALL checkInt("driver error 1438 (Oracle: precision) is 400", st, 400)

    # SQLSTATE class 22 (data exception) is the client's value
    CALL classifySqlState("22001") RETURNING st, cd, msg
    CALL checkInt("SQLSTATE 22001 (string too long) is 400", st, 400)
    CALL checkStr("...code BadRequest", cd, "BadRequest")
    CALL checkTrue("...a fixed message, no driver text",
        msg == "A value does not fit its column (too long or out of range)")
    CALL classifySqlState("22003") RETURNING st, cd, msg
    CALL checkInt("SQLSTATE 22003 (out of range) is 400", st, 400)
    CALL classifySqlState("23505") RETURNING st, cd, msg
    CALL checkTrue("SQLSTATE 23505 (integrity) is left to the SQLCODE", st IS NULL)
    CALL classifySqlState("HY000") RETURNING st, cd, msg
    CALL checkTrue("a generic SQLSTATE is left to the SQLCODE", st IS NULL)
    CALL classifySqlState("2") RETURNING st, cd, msg
    CALL checkTrue("a malformed SQLSTATE is ignored", st IS NULL)
    CALL classifySqlState(NULL) RETURNING st, cd, msg
    CALL checkTrue("a missing SQLSTATE is ignored", st IS NULL)

    # A value that does not fit its column is the caller's mistake: 400, never
    # 500. Engines differ in what they enforce (Informix truncates a long
    # string, SQLite stores any size), so a write the engine accepts is fine;
    # the check is that a refusal is never reported as a server error.
    LET sw = insertRow(ent, payloadOf(ent, ODataTypes.WRITE_OP_CREATE,
        "{'Code':'LONG1','Note':'0123456789012345678901234567890123456789012345678901234567890123456789'}"))
    CALL showIf(sw)
    CALL checkTrue("an over-long string is accepted or 400, never 500",
        sw.ok OR sw.status == 400)
    LET sw = insertRow(ent, payloadOf(ent, ODataTypes.WRITE_OP_CREATE,
        "{'Code':'BIG1','Price':'99999999999.99'}"))
    CALL showIf(sw)
    CALL checkTrue("an out-of-range decimal is accepted or 400, never 500",
        sw.ok OR sw.status == 400)

    # An empty JSON string is bound as an empty string, not turned into NULL
    # (OData: "" and null differ). What the table then holds is the engine's
    # choice, so this only reports it.
    LET sw = insertRow(ent, payloadOf(ent, ODataTypes.WRITE_OP_CREATE,
        "{'Code':'EMPTY1','Note':''}"))
    CALL checkTrue("an empty string is accepted for a nullable column", sw.ok)
    DISPLAY SFMT("  (empty string stored: NULL=%1, zero-length=%2)",
        countRows("odw_items", "code = 'EMPTY1' AND note IS NULL"),
        countRows("odw_items", "code = 'EMPTY1' AND note IS NOT NULL"))

    CALL cleanAll()
END FUNCTION

# ---------------------------------------------------------------------------
# ODataWrite.execute: the pipeline, generic write only
# ---------------------------------------------------------------------------

FUNCTION testPipelineBasics()
    DEFINE ent, codes, lines ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE out ODataTypes.T_ODataWriteOutcome
    DEFINE row util.JSONObject
    DEFINE newId STRING

    CALL ODataWrite.clearHooks()
    CALL ODataConfig.findEntity("Items") RETURNING ent.*, found
    CALL ODataConfig.findEntity("Codes") RETURNING codes.*, found
    CALL ODataConfig.findEntity("Lines") RETURNING lines.*, found

    # create: the new key and the stored entity come back
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL,
        "{'Code':'P1','Qty':1,'ID':77,'Computed':'x'}"))
    CALL checkTrue("create ok", out.ok)
    CALL checkInt("create returns one key part", out.keys.getLength(), 1)
    CALL checkStr("create key is the property", out.keys[1].name, "ID")
    LET newId = out.keys[1].value
    CALL checkTrue("the key is database generated, not the client's 77", newId != "77")
    CALL checkStr("create returns the stored entity", out.entity.get("Code"), "P1")
    CALL checkStr("the entity carries the key", ODataPayload.jsonText(out.entity, "ID"), newId)
    CALL checkTrue("readOnly Computed was ignored", out.entity.get("Computed") IS NULL)

    # create with a string key
    LET out = ODataWrite.execute(codes, request(ODataTypes.WRITE_OP_CREATE, NULL,
        "{'Code':'S1','Label':'one'}"))
    CALL checkTrue("create with a client key ok", out.ok)
    CALL checkStr("client key comes back", out.keys[1].value, "S1")

    # duplicate: 409 and no change
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'P1'}"))
    CALL checkTrue("duplicate create fails", NOT out.ok)
    CALL checkInt("duplicate create is 409", out.status, 409)
    CALL checkInt("still one P1", countRows("odw_items", "code = 'P1'"), 1)

    # PATCH merges
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_UPDATE, newId,
        "{'Qty':2,'Note':'patched'}"))
    CALL checkTrue("patch ok", out.ok)
    LET row = fetchOneByKey(ent, newId)
    CALL checkInt("patch changed Qty", row.get("Qty"), 2)
    CALL checkStr("patch changed Note", row.get("Note"), "patched")
    CALL checkStr("patch left Code alone", row.get("Code"), "P1")

    # PATCH {} is a no-op that still succeeds
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_UPDATE, newId, "{}"))
    CALL checkTrue("empty patch is a no-op success", out.ok)

    # PUT replaces: what the body leaves out becomes NULL
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_REPLACE, newId, "{'Code':'P1','Qty':9}"))
    CALL checkTrue("replace ok", out.ok)
    LET row = fetchOneByKey(ent, newId)
    CALL checkInt("replace set Qty", row.get("Qty"), 9)
    CALL checkTrue("replace nulled Note", row.get("Note") IS NULL)

    # PATCH / PUT / DELETE of a missing entity: 404, no upsert
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_UPDATE, "424242", "{'Qty':1}"))
    CALL checkInt("patch of a missing entity is 404", out.status, 404)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_REPLACE, "424242", "{'Code':'ZZ'}"))
    CALL checkInt("put of a missing entity is 404", out.status, 404)
    CALL checkInt("no upsert happened", countRows("odw_items", "code = 'ZZ'"), 0)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_DELETE, "424242", NULL))
    CALL checkInt("delete of a missing entity is 404", out.status, 404)

    # a bad key value is 400
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_DELETE, "abc", NULL))
    CALL checkInt("a malformed key is 400", out.status, 400)

    # composite key
    LET out = ODataWrite.execute(lines, request(ODataTypes.WRITE_OP_CREATE, NULL,
        "{'OrderNo':5,'LineNo':2,'Qty':8}"))
    CALL checkTrue("create with a composite key", out.ok)
    CALL checkInt("composite key has two parts", out.keys.getLength(), 2)
    LET out = ODataWrite.execute(lines, requestKeyed(ODataTypes.WRITE_OP_DELETE, "OrderNo=5,LineNo=2",
        "OrderNo", "5", "LineNo", "2", NULL))
    CALL checkTrue("delete with a composite key", out.ok)
    CALL checkInt("composite row is gone", countRows("odw_lines", "orderno = 5"), 0)

    # DELETE
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_DELETE, newId, NULL))
    CALL checkTrue("delete ok", out.ok)
    CALL checkInt("row is gone", countRows("odw_items", "code = 'P1'"), 0)

    # a request that fails validation never touches the database
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'V1','Nme':1}"))
    CALL checkInt("invalid body is 400", out.status, 400)
    CALL checkStr("...naming the property", out.target, "Nme")
    CALL checkInt("...and nothing was written", countRows("odw_items", "code = 'V1'"), 0)

    CALL cleanAll()
END FUNCTION

FUNCTION testPipelineGates()
    DEFINE ent, frozen ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE out ODataTypes.T_ODataWriteOutcome
    DEFINE newId STRING
    DEFINE wr ODataTypes.T_ODataWriteRequest

    CALL ODataWrite.clearHooks()
    CALL ODataConfig.findEntity("Items") RETURNING ent.*, found
    CALL ODataConfig.findEntity("Frozen") RETURNING frozen.*, found

    # an entity set that did not opt in is read-only: 405, listing what it allows
    LET out = ODataWrite.execute(frozen, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'F'}"))
    CALL checkInt("POST to a read-only set is 405", out.status, 405)
    CALL checkStr("405 code", out.code, "MethodNotAllowed")
    CALL checkStr("405 Allow is GET only", out.allow, "GET")
    LET out = ODataWrite.execute(frozen, request(ODataTypes.WRITE_OP_UPDATE, "1", "{'Code':'F'}"))
    CALL checkInt("PATCH on a read-only set is 405", out.status, 405)
    LET out = ODataWrite.execute(frozen, request(ODataTypes.WRITE_OP_DELETE, "1", NULL))
    CALL checkInt("DELETE on a read-only set is 405", out.status, 405)
    CALL checkInt("nothing was written", countRows("odw_items", "code = 'F'"), 0)

    # the verb must fit the URL: no POST to Set(key), no PATCH/PUT/DELETE to Set
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, "1", "{'Code':'X'}"))
    CALL checkInt("POST to an entity is 405", out.status, 405)
    CALL checkStr("Allow on an entity URL", out.allow, "GET, PATCH, PUT, DELETE")
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_UPDATE, NULL, "{'Code':'X'}"))
    CALL checkInt("PATCH to a collection is 405", out.status, 405)
    CALL checkStr("Allow on a collection URL", out.allow, "GET, POST")
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_DELETE, NULL, NULL))
    CALL checkInt("DELETE of a collection is 405", out.status, 405)

    # preconditions: no ETags are issued, so only * can match
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'G1'}"))
    LET newId = out.keys[1].value
    LET wr = request(ODataTypes.WRITE_OP_UPDATE, newId, "{'Qty':1}")
    LET wr.ifMatch = "*"
    LET out = ODataWrite.execute(ent, wr)
    CALL checkTrue("If-Match: * is honoured", out.ok)
    LET wr.ifMatch = 'W/"abc"'
    LET out = ODataWrite.execute(ent, wr)
    CALL checkInt("a specific If-Match is 412", out.status, 412)
    CALL checkStr("412 code", out.code, "PreconditionFailed")
    LET wr.ifMatch = NULL
    LET wr.ifNoneMatch = "*"
    LET out = ODataWrite.execute(ent, wr)
    CALL checkInt("If-None-Match: * on an existing entity is 412", out.status, 412)
    LET wr = request(ODataTypes.WRITE_OP_DELETE, newId, NULL)
    LET wr.ifMatch = '"nope"'
    LET out = ODataWrite.execute(ent, wr)
    CALL checkInt("a specific If-Match blocks a delete too", out.status, 412)
    CALL checkInt("...and the row is still there", countRows("odw_items", "code = 'G1'"), 1)

    CALL cleanAll()
END FUNCTION

# ---------------------------------------------------------------------------
# ODataWrite.execute: BEFORE and AFTER hooks
# ---------------------------------------------------------------------------

FUNCTION testPipelineHooks()
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE out ODataTypes.T_ODataWriteOutcome
    DEFINE row util.JSONObject
    DEFINE ok BOOLEAN
    DEFINE newId STRING

    CALL ODataWrite.clearHooks()
    CALL ODataConfig.findEntity("Items") RETURNING ent.*, found

    # BEFORE stamps a server-set value, which reaches the database
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_BEFORE, NULL,
        FUNCTION WriteTestRules.beforeStamp)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'H1','Note':'client'}"))
    CALL checkTrue("create with a stamping hook", out.ok)
    CALL checkStr("the hook's value won over the client's", out.entity.get("Note"), "stamped:create")
    LET newId = out.keys[1].value
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_REPLACE, newId, "{'Code':'H1'}"))
    LET row = fetchOneByKey(ent, newId)
    CALL checkStr("the stamp applies to PUT too", row.get("Note"), "stamped:replace")

    # BEFORE vetoes: a 409 naming the property, and nothing is written
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_BEFORE, NULL,
        FUNCTION WriteTestRules.beforeVeto)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'VETO'}"))
    CALL checkInt("a before-hook can veto a create", out.status, 409)
    CALL checkStr("veto code is derived from the status", out.code, "Conflict")
    CALL checkStr("veto message", out.message, "That code is reserved")
    CALL checkStr("veto target", out.target, "Code")
    CALL checkInt("a vetoed create wrote nothing", countRows("odw_items", "code = 'VETO'"), 0)

    # the hook sees the entity as it is now (current) and can veto a delete
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'KEEP'}"))
    LET newId = out.keys[1].value
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_DELETE, newId, NULL))
    CALL checkInt("a before-hook sees current and vetoes the delete", out.status, 409)
    CALL checkInt("the vetoed row is still there", countRows("odw_items", "code = 'KEEP'"), 1)
    CALL ODataWrite.clearHooks()

    # AFTER rejects: the SQL write is rolled back with it
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_AFTER, NULL,
        FUNCTION WriteTestRules.afterVeto)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'AFTERVETO'}"))
    CALL checkInt("an after-hook can veto", out.status, 422)
    CALL checkStr("explicit code kept", out.code, "Unprocessable")
    CALL checkInt("...and its write is rolled back", countRows("odw_items", "code = 'AFTERVETO'"), 0)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'OKAY'}"))
    CALL checkTrue("the same hook lets other requests through", out.ok)
    CALL ODataWrite.clearHooks()

    # AFTER sees the stored entity and the key
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_AFTER, NULL,
        FUNCTION WriteTestRules.afterRecord)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'SEE1'}"))
    CALL checkStr("after-hook context on create", WriteTestRules.lastSeen(),
        "create|after|keys=1|stored=SEE1|current=NULL")
    LET newId = out.keys[1].value
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_UPDATE, newId, "{'Qty':3}"))
    CALL checkStr("after-hook context on update", WriteTestRules.lastSeen(),
        "update|after|keys=1|stored=SEE1|current=SEE1")
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_DELETE, newId, NULL))
    CALL checkStr("after-hook context on delete (no stored entity)", WriteTestRules.lastSeen(),
        "delete|after|keys=1|stored=NULL|current=SEE1")
    CALL ODataWrite.clearHooks()

    # a hook that writes and then faults: the pipeline answers 500 and rolls back
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_BEFORE, NULL,
        FUNCTION WriteTestRules.beforeWriteThenFault)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'BOOM'}"))
    CALL checkInt("a faulting hook is 500", out.status, 500)
    CALL checkInt("what the hook wrote was rolled back", countRows("odw_items", "code = 'FAULTED'"), 0)
    CALL checkInt("and so was the request's own write", countRows("odw_items", "code = 'BOOM'"), 0)
    CALL ODataWrite.clearHooks()

    # the connection is healthy afterwards: a normal write still commits
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'AFTERFAULT'}"))
    CALL checkTrue("the next request works after a rollback", out.ok)

    CALL cleanAll()
END FUNCTION

# ---------------------------------------------------------------------------
# ODataWrite.execute: an EXECUTE hook overrides the generic write
# ---------------------------------------------------------------------------

FUNCTION testPipelineOverride()
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE out ODataTypes.T_ODataWriteOutcome
    DEFINE row util.JSONObject
    DEFINE ok BOOLEAN
    DEFINE newId STRING

    CALL ODataWrite.clearHooks()
    CALL ODataConfig.findEntity("Items") RETURNING ent.*, found

    # override the CREATE: the hook's own INSERT runs (Qty forced to 777), the
    # generic INSERT does not, and the entity it returns is the response
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_EXECUTE,
        ODataTypes.WRITE_OP_CREATE, FUNCTION WriteTestRules.overrideCreate)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'O1','Qty':1}"))
    CALL checkTrue("overridden create ok", out.ok)
    CALL checkInt("the override's value was written, not the client's", out.entity.get("Qty"), 777)
    CALL checkTrue("the key was taken from the entity the hook returned", out.keys[1].value IS NOT NULL)
    LET newId = out.keys[1].value
    LET row = fetchOneByKey(ent, newId)
    CALL checkStr("it really is in the table", row.get("Note"), "override")
    CALL checkInt("one row, not two", countRows("odw_items", "code = 'O1'"), 1)

    # other operations of the entity still use the generic write
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_UPDATE, newId, "{'Qty':5}"))
    CALL checkTrue("an update still works", out.ok)
    LET row = fetchOneByKey(ent, newId)
    CALL checkInt("...with the generic UPDATE", row.get("Qty"), 5)

    # override the DELETE with a soft delete
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_EXECUTE,
        ODataTypes.WRITE_OP_DELETE, FUNCTION WriteTestRules.overrideSoftDelete)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_DELETE, newId, NULL))
    CALL checkTrue("overridden delete ok", out.ok)
    LET row = fetchOneByKey(ent, newId)
    CALL checkStr("the row is still there, marked deleted", row.get("Note"), "soft-deleted")

    # a default (all-operations) override that declines falls back to the generic write
    CALL ODataWrite.clearHooks()
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_EXECUTE, NULL,
        FUNCTION WriteTestRules.overrideDecline)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'O2','Qty':2}"))
    CALL checkTrue("a declining override falls back to the generic write", out.ok)
    CALL checkInt("generic value written", out.entity.get("Qty"), 2)

    # an override can reject
    CALL ODataWrite.clearHooks()
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_EXECUTE, NULL,
        FUNCTION WriteTestRules.overrideReject)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'O3'}"))
    CALL checkInt("an override can reject", out.status, 503)
    CALL checkInt("...and nothing was written", countRows("odw_items", "code = 'O3'"), 0)

    # before + execute + after together, all in one transaction: an AFTER veto
    # undoes what the EXECUTE override did
    CALL ODataWrite.clearHooks()
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_EXECUTE,
        ODataTypes.WRITE_OP_CREATE, FUNCTION WriteTestRules.overrideCreate)
    LET ok = ODataWrite.register("Items", ODataTypes.WRITE_PHASE_AFTER, NULL,
        FUNCTION WriteTestRules.afterVeto)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Code':'AFTERVETO'}"))
    CALL checkInt("an after-veto stops an overridden create", out.status, 422)
    CALL checkInt("the override's insert was rolled back", countRows("odw_items", "code = 'AFTERVETO'"), 0)

    CALL ODataWrite.clearHooks()
    CALL cleanAll()
END FUNCTION

# ---------------------------------------------------------------------------
# A function-backed entity has no generic write: it needs an EXECUTE hook
# ---------------------------------------------------------------------------

FUNCTION testPipelineFunctionEntity()
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE out ODataTypes.T_ODataWriteOutcome
    DEFINE ok BOOLEAN

    CALL ODataWrite.clearHooks()
    CALL ODataConfig.findEntity("Summary") RETURNING ent.*, found

    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Name':'n'}"))
    CALL checkInt("no EXECUTE hook on a function entity is 501", out.status, 501)
    CALL checkStr("501 code", out.code, "NotImplemented")

    LET ok = ODataWrite.register("Summary", ODataTypes.WRITE_PHASE_EXECUTE,
        ODataTypes.WRITE_OP_CREATE, FUNCTION WriteTestRules.functionCreate)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Name':'made'}"))
    CALL checkTrue("an EXECUTE hook implements the write", out.ok)
    IF out.ok THEN
        CALL checkStr("the hook's entity is returned", out.entity.get("Name"), "made")
        CALL checkStr("its key is used", out.keys[1].value, "5")
    END IF

    # a hook that declines gets no generic fallback on a function entity
    CALL ODataWrite.clearHooks()
    LET ok = ODataWrite.register("Summary", ODataTypes.WRITE_PHASE_EXECUTE, NULL,
        FUNCTION WriteTestRules.overrideDecline)
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL, "{'Name':'n'}"))
    CALL checkInt("declining on a function entity is 501", out.status, 501)

    # update is not enabled on Summary at all: 405
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_UPDATE, "5", "{'Name':'n'}"))
    CALL checkInt("a function entity without updatable is 405", out.status, 405)
    CALL ODataWrite.clearHooks()
END FUNCTION

# ---------------------------------------------------------------------------
# A service with identifierQuote set: every identifier is quoted, and the key the
# database generates still comes back. (The MariaDB, PostgreSQL and Oracle drivers
# report no generated key for an INSERT whose table name is quoted, which made
# every create on a SERIAL entity fail with "the key could not be determined".)
# Runs last: it replaces the loaded configuration.
# ---------------------------------------------------------------------------

FUNCTION testQuotedIdentifiers()
    DEFINE cfg, row util.JSONObject
    DEFINE q, newId STRING
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE sw ODataTypes.T_ODataSqlWriteResult
    DEFINE out ODataTypes.T_ODataWriteOutcome
    DEFINE keys DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart

    LET q = fgl_getenv("ODATA_WRITE_QUOTE")
    IF q IS NULL OR q.getLength() == 0 THEN
        LET q = "`"
    END IF
    IF q == "none" THEN
        DISPLAY "  (quoted-identifier test skipped: ODATA_WRITE_QUOTE=none)"
        RETURN
    END IF

    LET cfg = jsonOf("{'service':'wquote','namespace':'WQ','entities':[{'name':'QItems','entityType':'QItem','provider':'sql','source':'odw_items','key':'ID','insertable':true,'updatable':true,'deletable':true,'properties':[{'name':'ID','column':'id','type':'Edm.Int32','key':true,'readOnly':true},{'name':'Code','column':'code','type':'Edm.String'},{'name':'Qty','column':'qty','type':'Edm.Int32'}]}]}")
    CALL cfg.put("identifierQuote", q)
    CALL checkTrue("the quoted configuration loads", ODataConfig.loadConfigFromString(cfg.toString()))
    CALL checkStr("identifierQuote is in force", ODataConfig.getIdentifierQuote(), q)
    CALL ODataConfig.findEntity("QItems") RETURNING ent.*, found
    CALL checkTrue("the entity has a database-generated key", ODataConfig.generatedKeyProperty(ent) IS NOT NULL)

    # the generic writer
    LET sw = insertRow(ent, payloadOf(ent, ODataTypes.WRITE_OP_CREATE, "{'Code':'Q1','Qty':3}"))
    IF NOT sw.ok THEN
        DISPLAY SFMT("  (insert failed: %1 %2 - %3)", sw.status, sw.code, sw.message)
    END IF
    CALL checkTrue("a quoted insert ok", sw.ok)
    CALL checkInt("a quoted insert affected one row", sw.rowsAffected, 1)
    CALL checkTrue("a quoted insert still reports the generated key",
        sw.generatedKey IS NOT NULL AND sw.generatedKey > 0)
    IF sw.generatedKey IS NULL THEN
        # nothing below can address the row; fail cleanly rather than on a NULL key
        CALL cleanAll()
        RETURN
    END IF

    LET keys[1].name = "ID"
    LET keys[1].value = sw.generatedKey
    LET row = fetchOne(ent, keys)
    CALL checkTrue("the quoted read finds the new row", row IS NOT NULL)
    IF row IS NOT NULL THEN
        CALL checkStr("the quoted read returns its data", row.get("Code"), "Q1")
    END IF
    LET sw = updateRow(ent, keys, payloadOf(ent, ODataTypes.WRITE_OP_UPDATE, "{'Qty':4}"))
    CALL checkTrue("a quoted update ok", sw.ok)
    CALL checkInt("a quoted update affected one row", sw.rowsAffected, 1)
    LET sw = deleteRow(ent, keys)
    CALL checkTrue("a quoted delete ok", sw.ok)
    CALL checkInt("a quoted delete affected one row", sw.rowsAffected, 1)

    # the whole pipeline: this is where the missing key surfaced, as a 500
    CALL ODataWrite.clearHooks()
    LET out = ODataWrite.execute(ent, request(ODataTypes.WRITE_OP_CREATE, NULL,
        "{'Code':'Q2','Qty':1}"))
    IF NOT out.ok THEN
        DISPLAY SFMT("  (create refused: %1 %2 - %3)", out.status, out.code, out.message)
    END IF
    CALL checkTrue("a quoted create through the pipeline ok", out.ok)
    IF out.ok THEN
        LET newId = out.keys[1].value
        CALL checkTrue("the pipeline returns the generated key", newId IS NOT NULL)
        CALL checkStr("the pipeline returns the stored entity", out.entity.get("Code"), "Q2")
    END IF
    CALL cleanAll()
END FUNCTION

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# A write request against a single-key entity. keyVal NULL addresses the set.
FUNCTION request(op STRING, keyVal STRING, body STRING)
    RETURNS ODataTypes.T_ODataWriteRequest
    DEFINE wr ODataTypes.T_ODataWriteRequest
    LET wr.operation = op
    IF keyVal IS NOT NULL THEN
        LET wr.isKeyReq = TRUE
        LET wr.keyText = keyVal
        LET wr.keyParts[1].name = ""
        LET wr.keyParts[1].value = keyVal
    END IF
    IF body IS NOT NULL THEN
        LET wr.body = jsonOf(body)
    END IF
    LET wr.auth.user = "tester"
    RETURN wr
END FUNCTION

# A write request against a composite-key entity.
FUNCTION requestKeyed(
    op STRING, keyText STRING, n1 STRING, v1 STRING, n2 STRING, v2 STRING, body STRING)
    RETURNS ODataTypes.T_ODataWriteRequest
    DEFINE wr ODataTypes.T_ODataWriteRequest
    LET wr = request(op, NULL, body)
    LET wr.isKeyReq = TRUE
    LET wr.keyText = keyText
    LET wr.keyParts[1].name = n1
    LET wr.keyParts[1].value = v1
    LET wr.keyParts[2].name = n2
    LET wr.keyParts[2].value = v2
    RETURN wr
END FUNCTION

# Test bodies are written with single quotes (so they sit inside a BDL string
# without escapes); turn them into real JSON.
FUNCTION jsonOf(text STRING) RETURNS util.JSONObject
    RETURN util.JSONObject.parse(text.replaceAll("'", "\""))
END FUNCTION

# The validated payload for a body (the test must have it validate).
FUNCTION payloadOf(ent ODataTypes.T_ODataEntity, op STRING, body STRING)
    RETURNS util.JSONObject
    DEFINE pr ODataTypes.T_ODataPayloadResult
    LET pr = ODataPayload.validate(ent, op, jsonOf(body))
    IF NOT pr.ok THEN
        DISPLAY SFMT("FATAL: test body did not validate: %1 (%2)", body, pr.message)
        EXIT PROGRAM 2
    END IF
    RETURN pr.payload
END FUNCTION

FUNCTION validate(ent ODataTypes.T_ODataEntity, op STRING, body STRING)
    RETURNS ODataTypes.T_ODataPayloadResult
    DEFINE json util.JSONObject
    IF body IS NOT NULL THEN
        LET json = jsonOf(body)
    END IF
    RETURN ODataPayload.validate(ent, op, json)
END FUNCTION

# The single JSON row for a key, or NULL.
FUNCTION fetchOne(
    ent ODataTypes.T_ODataEntity, keys DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart)
    RETURNS util.JSONObject
    DEFINE rr ODataTypes.T_ODataResult
    LET rr = ODataProvider.fetchByKeys(ent, keys)
    IF NOT rr.ok THEN
        RETURN NULL
    END IF
    RETURN rr.rows.get(1)
END FUNCTION

FUNCTION fetchOneByKey(ent ODataTypes.T_ODataEntity, keyVal STRING)
    RETURNS util.JSONObject
    DEFINE keys DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart
    LET keys[1].name = ""
    LET keys[1].value = keyVal
    RETURN fetchOne(ent, keys)
END FUNCTION

# The Wide column of an item, read straight from the table as text.
FUNCTION wideValue(itemCode STRING) RETURNS STRING
    DEFINE w DECIMAL(24,4)
    DEFINE s STRING
    SELECT odw_items.wide INTO w FROM odw_items WHERE odw_items.code = itemCode
    LET s = w
    RETURN s
END FUNCTION

FUNCTION fetchId(itemCode STRING) RETURNS STRING
    DEFINE itemId INTEGER
    SELECT odw_items.id INTO itemId FROM odw_items WHERE odw_items.code = itemCode
    RETURN itemId
END FUNCTION

# SELECT COUNT(*) FROM tbl WHERE cond, by dynamic SQL.
FUNCTION countRows(tbl STRING, cond STRING) RETURNS INTEGER
    DEFINE sqlObj base.SqlHandle
    DEFINE n INTEGER
    LET sqlObj = base.SqlHandle.create()
    CALL sqlObj.prepare(SFMT("SELECT COUNT(*) FROM %1 WHERE %2", tbl, cond))
    CALL sqlObj.open()
    CALL sqlObj.fetch()
    LET n = sqlObj.getResultValue(1)
    CALL sqlObj.close()
    RETURN n
END FUNCTION

FUNCTION cleanAll()
    DELETE FROM odw_kids
    DELETE FROM odw_parents
    DELETE FROM odw_items
    DELETE FROM odw_codes
    DELETE FROM odw_lines
END FUNCTION

FUNCTION expectBad(
    ent ODataTypes.T_ODataEntity, label STRING, body STRING, target STRING)
    DEFINE pr ODataTypes.T_ODataPayloadResult
    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, body)
    CALL checkTrue(SFMT("%1: refused", label), NOT pr.ok)
    CALL checkInt(SFMT("%1: 400", label), pr.status, 400)
    CALL checkStr(SFMT("%1: target", label), pr.target, target)
END FUNCTION

FUNCTION expectStatus(
    ent ODataTypes.T_ODataEntity, label STRING, body STRING, st INTEGER)
    DEFINE pr ODataTypes.T_ODataPayloadResult
    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, body)
    CALL checkInt(label, pr.status, st)
END FUNCTION

FUNCTION expectGood(
    ent ODataTypes.T_ODataEntity, label STRING, body STRING, prop STRING, want STRING)
    DEFINE pr ODataTypes.T_ODataPayloadResult
    LET pr = validate(ent, ODataTypes.WRITE_OP_CREATE, body)
    CALL checkTrue(SFMT("%1: accepted", label), pr.ok)
    IF pr.ok THEN
        CALL checkStr(SFMT("%1: canonical value", label),
            ODataPayload.jsonText(pr.payload, prop), want)
    END IF
END FUNCTION

FUNCTION checkInt(label STRING, got INTEGER, want INTEGER)
    IF got == want THEN
        LET m_pass = m_pass + 1
    ELSE
        LET m_fail = m_fail + 1
        DISPLAY SFMT("FAIL: %1 (got %2, want %3)", label, got, want)
    END IF
END FUNCTION

FUNCTION checkStr(label STRING, got STRING, want STRING)
    IF got == want THEN
        LET m_pass = m_pass + 1
    ELSE
        LET m_fail = m_fail + 1
        DISPLAY SFMT("FAIL: %1 (got '%2', want '%3')", label, got, want)
    END IF
END FUNCTION

FUNCTION checkTrue(label STRING, cond BOOLEAN)
    IF cond THEN
        LET m_pass = m_pass + 1
    ELSE
        LET m_fail = m_fail + 1
        DISPLAY SFMT("FAIL: %1 (expected TRUE)", label)
    END IF
END FUNCTION
