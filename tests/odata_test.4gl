################################################################################
# odata_test.4gl
#
# Assert-based regression suite for odatalib. Runs the whole query pipeline
# (config -> ODataQuery -> provider -> ODataExpand -> ODataSerializer) against a
# self-contained in-memory SQLite database — no external server, just the Genero
# toolchain — so it can run in CI (`make test`). Exits non-zero if any check
# fails.
#
# Reuses the example seed (NorthwindCreate) + function provider
# (NorthwindFunctions) and the SQLite config examples/northwind.odata, which now
# declares Customers<->Orders navigation so $expand / lambda are covered too.
################################################################################
IMPORT util
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataConfig
IMPORT FGL com.fourjs.odatalib.ODataQuery
IMPORT FGL com.fourjs.odatalib.ODataProvider
IMPORT FGL com.fourjs.odatalib.ODataExpand
IMPORT FGL com.fourjs.odatalib.ODataAuth
IMPORT FGL com.fourjs.odatalib.ODataSerializer
IMPORT FGL com.fourjs.odatalib.ODataFunctionProvider
IMPORT FGL com.fourjs.odatalib.ODataWrite
IMPORT FGL NorthwindCreate
IMPORT FGL NorthwindFunctions
IMPORT FGL WriteTestHooks

DEFINE m_pass, m_fail INTEGER

MAIN
    DEFINE cfg STRING

    CONNECT TO ":memory:+driver='dbmsqt'"
    CALL NorthwindCreate.createDatabase()

    LET cfg = fgl_getenv("ODATA_TEST_CONFIG")
    IF cfg IS NULL OR cfg.getLength() == 0 THEN
        LET cfg = "northwind.odata"
    END IF
    IF NOT ODataConfig.loadConfigFromFile(cfg) THEN
        DISPLAY "FATAL: could not load config ", cfg
        EXIT PROGRAM 2
    END IF
    CALL ODataFunctionProvider.register(
        "CountrySummary", FUNCTION NorthwindFunctions.provideCountrySummary)

    CALL testMetadata()
    CALL testCollectionAndFilter()
    CALL testFilterFunctions()
    CALL testInNullContains()
    CALL testOrderAndPaging()
    CALL testKeyLookup()
    CALL testExpand()
    CALL testLambda()
    CALL testApply()
    CALL testFunctionProvider()
    CALL testWriteBuilders()
    CALL testWriteRegistration()
    CALL testWriteResolution()
    CALL testWriteNormalise()
    CALL testWriteContext()
    CALL testErrors()
    CALL testTopSkipBounds()
    CALL testExpandAuth()        # registers a global authorizer
    CALL testFilterLambdaAuth()  # last: relies on the scope authorizer

    DISPLAY ""
    DISPLAY SFMT("==== odatalib tests: %1 passed, %2 failed ====", m_pass, m_fail)
    IF m_fail > 0 THEN
        EXIT PROGRAM 1
    END IF
END MAIN

# ---------------------------------------------------------------------------
# Test cases
# ---------------------------------------------------------------------------

FUNCTION testMetadata()
    DEFINE xml STRING
    LET xml = ODataSerializer.buildMetadata()
    CALL checkTrue("metadata has <NavigationProperty",
        xml.getIndexOf("<NavigationProperty", 1) > 0)
    CALL checkTrue("metadata has <NavigationPropertyBinding",
        xml.getIndexOf("<NavigationPropertyBinding", 1) > 0)
    CALL checkTrue("metadata has Customers EntitySet",
        xml.getIndexOf('<EntitySet Name="Customers"', 1) > 0)
END FUNCTION

FUNCTION testCollectionAndFilter()
    DEFINE r ODataTypes.T_ODataResult
    LET r = runColl("Customers", NULL, NULL, NULL, NULL, "true", NULL, NULL, NULL)
    CALL checkInt("Customers count", r.count, 6)
    CALL checkInt("Customers rows", r.rows.getLength(), 6)

    LET r = runColl("Customers", NULL, "Country eq 'Germany'", NULL, NULL, "true",
        NULL, NULL, NULL)
    CALL checkInt("Germany count", r.count, 4)

    LET r = runColl("Customers", NULL,
        "Country eq 'Germany' and CompanyName eq 'Frankenversand'", NULL, NULL,
        NULL, NULL, NULL, NULL)
    CALL checkInt("and-filter rows", r.rows.getLength(), 1)

    LET r = runColl("Customers", NULL,
        "not (Country eq 'Germany')", NULL, NULL, "true", NULL, NULL, NULL)
    CALL checkInt("not Germany count", r.count, 2)
END FUNCTION

FUNCTION testFilterFunctions()
    DEFINE r ODataTypes.T_ODataResult
    LET r = runColl("Customers", NULL, "tolower(Country) eq 'germany'", NULL,
        NULL, "true", NULL, NULL, NULL)
    CALL checkInt("tolower(Country)=germany", r.count, 4)

    LET r = runColl("Customers", NULL, "length(CompanyName) gt 23", NULL, NULL,
        "true", NULL, NULL, NULL)
    # 'Ana Trujillo Emparedados' (24) and 'Drachenblut Delikatessen' (24);
    # 'Blauer See Delikatessen' is 23, excluded.
    CALL checkInt("length(CompanyName)>23", r.count, 2)

    LET r = runColl("Orders", NULL, "round(Freight) eq 32", NULL, NULL, "true",
        NULL, NULL, NULL)
    CALL checkInt("round(Freight)=32", r.count, 1)
END FUNCTION

FUNCTION testInNullContains()
    DEFINE r ODataTypes.T_ODataResult
    LET r = runColl("Customers", NULL, "CustomerID in ('ALFKI','BLAUS')", NULL,
        NULL, "true", NULL, NULL, NULL)
    CALL checkInt("in-list count", r.count, 2)

    LET r = runColl("Customers", NULL, "contains(CompanyName,'Delikatessen')",
        NULL, NULL, "true", NULL, NULL, NULL)
    CALL checkInt("contains Delikatessen", r.count, 2)

    LET r = runColl("Customers", NULL, "Country ne null", NULL, NULL, "true",
        NULL, NULL, NULL)
    CALL checkInt("Country ne null", r.count, 6)
END FUNCTION

FUNCTION testOrderAndPaging()
    DEFINE r ODataTypes.T_ODataResult
    DEFINE obj util.JSONObject
    LET r = runColl("Customers", "CustomerID", NULL, "2", NULL, NULL, NULL, NULL,
        NULL)
    CALL checkInt("top=2 rows", r.rows.getLength(), 2)

    LET r = runColl("Orders", "OrderID,Freight", NULL, NULL, NULL, NULL,
        "Freight desc", NULL, NULL)
    LET obj = r.rows.get(1)
    CALL checkInt("orderby Freight desc -> 10250 first", obj.get("OrderID"), 10250)
END FUNCTION

FUNCTION testKeyLookup()
    DEFINE r ODataTypes.T_ODataResult
    DEFINE obj util.JSONObject
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    CALL ODataConfig.findEntity("Customers") RETURNING ent.*, found
    LET r = ODataProvider.fetchByKey(ent, "ALFKI")
    CALL checkTrue("key lookup ok", r.ok AND r.rows.getLength() == 1)
    IF r.rows.getLength() == 1 THEN
        LET obj = r.rows.get(1)
        CALL checkStr("ALFKI CompanyName", obj.get("CompanyName"),
            "Alfreds Futterkiste")
    END IF
END FUNCTION

FUNCTION testExpand()
    DEFINE q ODataTypes.T_ODataQuery
    DEFINE r ODataTypes.T_ODataResult
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE obj util.JSONObject
    DEFINE arr util.JSONArray
    DEFINE found, eok BOOLEAN
    DEFINE ecode, emsg STRING

    CALL ODataConfig.findEntity("Customers") RETURNING ent.*, found
    LET r = ODataProvider.fetchByKey(ent, "ALFKI")
    LET q = ODataQuery.parse(NULL, NULL, NULL, NULL, NULL, NULL, "Orders", NULL)
    CALL checkTrue("expand parse ok", q.ok)
    CALL ODataExpand.apply(ent, q, r.rows) RETURNING eok, ecode, emsg
    CALL checkTrue("expand apply ok", eok)
    LET obj = r.rows.get(1)
    LET arr = obj.get("Orders")
    CALL checkTrue("ALFKI Orders array present", arr IS NOT NULL)
    IF arr IS NOT NULL THEN
        CALL checkInt("ALFKI expanded Orders = 2", arr.getLength(), 2)
    END IF
END FUNCTION

#+ Regression for the $expand authorization-bypass issue: applyAuthorized must
#+ gate each expand target against the request principal. A principal allowed to
#+ read Customers but NOT Orders must not receive the expanded Orders (the nav
#+ property is omitted); granting Orders.read restores it. Registers the built-in
#+ scope authorizer, so it must run LAST (global authorizer state persists).
FUNCTION testExpandAuth()
    DEFINE q ODataTypes.T_ODataQuery
    DEFINE r ODataTypes.T_ODataResult
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE obj util.JSONObject
    DEFINE ctx ODataTypes.T_ODataAuthContext
    DEFINE found, eok BOOLEAN
    DEFINE ecode, emsg STRING

    CALL ODataConfig.findEntity("Customers") RETURNING ent.*, found
    CALL ODataAuth.configureScopes("", ".")
    CALL ODataAuth.useScopeAuthorizer()
    LET ctx.token = "test-token"

    # Denied target: scope grants Customers.read only -> Orders expansion omitted.
    LET r = ODataProvider.fetchByKey(ent, "ALFKI")
    LET q = ODataQuery.parse(NULL, NULL, NULL, NULL, NULL, NULL, "Orders", NULL)
    LET ctx.scope = "Customers.read"
    CALL ODataExpand.applyAuthorized(ent, q, r.rows, ctx) RETURNING eok, ecode, emsg
    CALL checkTrue("expand-auth: apply ok (deny is not an error)", eok)
    LET obj = r.rows.get(1)
    CALL checkTrue("expand-auth: denied Orders omitted", NOT obj.has("Orders"))

    # Granted target: scope grants Orders.read too -> Orders expansion present.
    LET r = ODataProvider.fetchByKey(ent, "ALFKI")
    LET q = ODataQuery.parse(NULL, NULL, NULL, NULL, NULL, NULL, "Orders", NULL)
    LET ctx.scope = "Customers.read Orders.read"
    CALL ODataExpand.applyAuthorized(ent, q, r.rows, ctx) RETURNING eok, ecode, emsg
    CALL checkTrue("expand-auth: apply ok (granted)", eok)
    LET obj = r.rows.get(1)
    CALL checkTrue("expand-auth: granted Orders present", obj.has("Orders"))
END FUNCTION

#+ Regression for the $filter lambda authorization gap: a lambda navigates to a
#+ target entity (here Orders), so a principal allowed to read Customers but not
#+ Orders must have the request REJECTED (not silently evaluated). Granting
#+ Orders.read allows it. Mirrors the $expand-auth gate but with a hard deny.
FUNCTION testFilterLambdaAuth()
    DEFINE q ODataTypes.T_ODataQuery
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE ctx ODataTypes.T_ODataAuthContext
    DEFINE found, allowed BOOLEAN
    DEFINE status INTEGER
    DEFINE msg STRING

    CALL ODataConfig.findEntity("Customers") RETURNING ent.*, found
    CALL ODataAuth.configureScopes("", ".")
    CALL ODataAuth.useScopeAuthorizer()
    LET ctx.token = "test-token"

    LET q = ODataQuery.parse("CustomerID", "Orders/any(o: o/Freight gt 50)",
        NULL, NULL, "true", NULL, NULL, NULL)
    CALL checkTrue("lambda-auth: parse ok", q.ok)

    # Denied target: Customers.read only -> request rejected with 403.
    LET ctx.scope = "Customers.read"
    CALL ODataAuth.authorizeFilterNav(ent, q, ctx) RETURNING allowed, status, msg
    CALL checkTrue("lambda-auth: denied target rejected", NOT allowed)
    CALL checkInt("lambda-auth: deny status 403", status, 403)

    # Granted target: Customers.read + Orders.read -> allowed.
    LET ctx.scope = "Customers.read Orders.read"
    CALL ODataAuth.authorizeFilterNav(ent, q, ctx) RETURNING allowed, status, msg
    CALL checkTrue("lambda-auth: granted target allowed", allowed)
END FUNCTION

FUNCTION testLambda()
    DEFINE r ODataTypes.T_ODataResult
    DEFINE obj util.JSONObject
    LET r = runColl("Customers", "CustomerID",
        "Orders/any(o: o/Freight gt 50)", NULL, NULL, "true", NULL, NULL, NULL)
    CALL checkInt("lambda any(Freight>50) count", r.count, 1)
    IF r.rows.getLength() == 1 THEN
        LET obj = r.rows.get(1)
        CALL checkStr("lambda match is FRANK", obj.get("CustomerID"), "FRANK")
    END IF
END FUNCTION

FUNCTION testApply()
    DEFINE r ODataTypes.T_ODataResult
    DEFINE obj util.JSONObject
    LET r = runColl("Orders", NULL, NULL, NULL, NULL, NULL, NULL, NULL,
        "aggregate($count as N)")
    CALL checkInt("aggregate rows", r.rows.getLength(), 1)
    IF r.rows.getLength() == 1 THEN
        LET obj = r.rows.get(1)
        CALL checkInt("aggregate $count N=4", obj.get("N"), 4)
    END IF

    LET r = runColl("Customers", NULL, NULL, NULL, NULL, NULL, NULL, NULL,
        "groupby((Country),aggregate($count as N))")
    CALL checkInt("groupby Country -> 3 groups", r.rows.getLength(), 3)
END FUNCTION

FUNCTION testFunctionProvider()
    DEFINE r ODataTypes.T_ODataResult
    LET r = runColl("CountrySummary", NULL, NULL, NULL, NULL, "true", NULL, NULL,
        NULL)
    CALL checkTrue("function provider ok", r.ok)
    CALL checkTrue("CountrySummary has rows", r.rows.getLength() > 0)
END FUNCTION

# ---------------------------------------------------------------------------
# Write callbacks: the one signature, the result builders, and ODataWrite.invoke
# ---------------------------------------------------------------------------

FUNCTION testWriteBuilders()
    DEFINE res ODataTypes.T_ODataWriteResult
    DEFINE o util.JSONObject

    LET res = ODataWrite.proceed()
    CALL checkStr("proceed outcome", res.outcome, ODataTypes.WRITE_OUTCOME_CONTINUE)

    LET res = ODataWrite.reject(409, "Conflict", "msg", "Country")
    CALL checkStr("reject outcome", res.outcome, ODataTypes.WRITE_OUTCOME_REJECT)
    CALL checkInt("reject status", res.status, 409)
    CALL checkStr("reject code", res.code, "Conflict")
    CALL checkStr("reject message", res.message, "msg")
    CALL checkStr("reject target", res.target, "Country")

    LET o = util.JSONObject.create()
    LET res = ODataWrite.handled(o)
    CALL checkStr("handled outcome", res.outcome, ODataTypes.WRITE_OUTCOME_HANDLED)
    CALL checkTrue("handled carries the entity", res.entity IS NOT NULL)
END FUNCTION

FUNCTION testWriteRegistration()
    DEFINE before, after STRING

    LET before = ODataTypes.WRITE_PHASE_BEFORE
    LET after = ODataTypes.WRITE_PHASE_AFTER
    CALL ODataWrite.clearHooks()

    CALL checkTrue("register default hook", ODataWrite.register("Customers",
        before, NULL, FUNCTION WriteTestHooks.hookContinue))
    CALL checkTrue("register per-operation hook", ODataWrite.register("Customers",
        before, ODataTypes.WRITE_OP_DELETE, FUNCTION WriteTestHooks.hookContinue))
    CALL checkTrue("register after hook", ODataWrite.register("Customers",
        after, NULL, FUNCTION WriteTestHooks.hookContinue))
    CALL checkTrue("register again replaces", ODataWrite.register("Customers",
        before, NULL, FUNCTION WriteTestHooks.hookContinue))
    CALL checkTrue("register an EXECUTE (override) hook", ODataWrite.register("Customers",
        ODataTypes.WRITE_PHASE_EXECUTE, ODataTypes.WRITE_OP_DELETE,
        FUNCTION WriteTestHooks.hookHandledNone))

    # A typo must be refused, not silently registered as a hook that never fires.
    CALL checkTrue("register refuses an unknown phase", NOT ODataWrite.register(
        "Customers", "befor", NULL, FUNCTION WriteTestHooks.hookContinue))
    CALL checkTrue("register refuses an unknown operation", NOT ODataWrite.register(
        "Customers", before, "insert", FUNCTION WriteTestHooks.hookContinue))
    CALL checkTrue("register refuses an empty entity", NOT ODataWrite.register(
        "", before, NULL, FUNCTION WriteTestHooks.hookContinue))
    CALL checkTrue("register refuses a NULL entity", NOT ODataWrite.register(
        NULL, before, NULL, FUNCTION WriteTestHooks.hookContinue))

    CALL checkTrue("hasHook: exact operation", ODataWrite.hasHook("Customers",
        before, ODataTypes.WRITE_OP_DELETE))
    CALL checkTrue("hasHook: falls back to the default", ODataWrite.hasHook("Customers",
        before, ODataTypes.WRITE_OP_CREATE))
    CALL checkTrue("hasHook: other entity has none", NOT ODataWrite.hasHook("Orders",
        before, ODataTypes.WRITE_OP_CREATE))
    CALL checkTrue("hasHook: refused registrations left nothing", NOT ODataWrite.hasHook(
        "Customers", "befor", NULL))

    CALL ODataWrite.clearHooks()
    CALL checkTrue("clearHooks empties the registry", NOT ODataWrite.hasHook("Customers",
        before, NULL))
END FUNCTION

# Exactly one hook runs per phase: the exact operation's if registered, else the
# entity default; nothing registered means continue.
FUNCTION testWriteResolution()
    DEFINE req ODataTypes.T_ODataWriteContext
    DEFINE res ODataTypes.T_ODataWriteResult

    CALL ODataWrite.clearHooks()
    LET req.entity = "Customers"
    LET req.phase = ODataTypes.WRITE_PHASE_BEFORE
    LET req.operation = ODataTypes.WRITE_OP_CREATE
    LET res = ODataWrite.invoke(req)
    CALL checkStr("no hook registered -> continue", res.outcome,
        ODataTypes.WRITE_OUTCOME_CONTINUE)

    CALL checkTrue("register default", ODataWrite.register("Customers",
        ODataTypes.WRITE_PHASE_BEFORE, NULL, FUNCTION WriteTestHooks.hookDefault))
    CALL checkTrue("register delete", ODataWrite.register("Customers",
        ODataTypes.WRITE_PHASE_BEFORE, ODataTypes.WRITE_OP_DELETE,
        FUNCTION WriteTestHooks.hookDelete))

    LET res = ODataWrite.invoke(req)
    CALL checkStr("create uses the default hook", res.message, "default hook")
    LET req.operation = ODataTypes.WRITE_OP_UPDATE
    LET res = ODataWrite.invoke(req)
    CALL checkStr("update uses the default hook", res.message, "default hook")
    LET req.operation = ODataTypes.WRITE_OP_DELETE
    LET res = ODataWrite.invoke(req)
    CALL checkStr("delete uses its own hook, not the default", res.message, "delete hook")

    # The after phase has its own slot; nothing registered there.
    LET req.phase = ODataTypes.WRITE_PHASE_AFTER
    LET res = ODataWrite.invoke(req)
    CALL checkStr("after phase is independent", res.outcome,
        ODataTypes.WRITE_OUTCOME_CONTINUE)

    # Another entity set is unaffected.
    LET req.phase = ODataTypes.WRITE_PHASE_BEFORE
    LET req.entity = "Orders"
    LET res = ODataWrite.invoke(req)
    CALL checkStr("other entity -> continue", res.outcome,
        ODataTypes.WRITE_OUTCOME_CONTINUE)
    CALL ODataWrite.clearHooks()
END FUNCTION

# Every way a hook can answer comes out of invoke in the one shape the pipeline
# expects, including the ways that break the contract.
FUNCTION testWriteNormalise()
    DEFINE req ODataTypes.T_ODataWriteContext
    DEFINE res ODataTypes.T_ODataWriteResult

    CALL ODataWrite.clearHooks()
    LET req.entity = "Customers"
    LET req.phase = ODataTypes.WRITE_PHASE_BEFORE
    LET req.operation = ODataTypes.WRITE_OP_UPDATE

    LET res = runHook(req, FUNCTION WriteTestHooks.hookContinue)
    CALL checkStr("continue", res.outcome, ODataTypes.WRITE_OUTCOME_CONTINUE)

    LET res = runHook(req, FUNCTION WriteTestHooks.hookUnset)
    CALL checkStr("outcome NULL -> continue", res.outcome,
        ODataTypes.WRITE_OUTCOME_CONTINUE)

    LET res = runHook(req, FUNCTION WriteTestHooks.hookRejectBare)
    CALL checkStr("bare reject outcome", res.outcome, ODataTypes.WRITE_OUTCOME_REJECT)
    CALL checkInt("bare reject status defaults to 400", res.status, 400)
    CALL checkStr("bare reject code from status", res.code, "BadRequest")
    CALL checkTrue("bare reject gets a message", res.message IS NOT NULL)

    LET res = runHook(req, FUNCTION WriteTestHooks.hookRejectConflict)
    CALL checkInt("409 reject status kept", res.status, 409)
    CALL checkStr("409 reject code from status", res.code, "Conflict")
    CALL checkStr("409 reject message kept", res.message, "The customer has open orders")
    CALL checkStr("409 reject target kept", res.target, "Country")

    LET res = runHook(req, FUNCTION WriteTestHooks.hookRejectCoded)
    CALL checkInt("coded reject status kept", res.status, 422)
    CALL checkStr("explicit code kept", res.code, "Unprocessable")

    LET res = runHook(req, FUNCTION WriteTestHooks.hookRejectBadStatus)
    CALL checkStr("bad status is a reject", res.outcome, ODataTypes.WRITE_OUTCOME_REJECT)
    CALL checkInt("bad status becomes 500", res.status, 500)
    CALL checkStr("bad status code", res.code, "InternalError")

    LET res = runHook(req, FUNCTION WriteTestHooks.hookUnknownOutcome)
    CALL checkInt("unknown outcome becomes 500", res.status, 500)
    CALL checkStr("unknown outcome is a reject", res.outcome,
        ODataTypes.WRITE_OUTCOME_REJECT)

    LET res = runHook(req, FUNCTION WriteTestHooks.hookFault)
    CALL checkStr("fault is a reject", res.outcome, ODataTypes.WRITE_OUTCOME_REJECT)
    CALL checkInt("fault becomes 500", res.status, 500)
    CALL checkStr("fault code", res.code, "InternalError")
    CALL checkTrue("fault message names the entity",
        res.message.getIndexOf("'Customers'", 1) > 0)
    CALL checkTrue("fault message says it was a runtime error",
        res.message.getIndexOf("runtime error", 1) > 0)

    # handled means something only in the EXECUTE phase: there, update / delete
    # need no entity and a create must return one.
    LET req.phase = ODataTypes.WRITE_PHASE_EXECUTE
    LET req.operation = ODataTypes.WRITE_OP_UPDATE
    LET res = runHook(req, FUNCTION WriteTestHooks.hookHandledNone)
    CALL checkStr("EXECUTE handled update without entity", res.outcome,
        ODataTypes.WRITE_OUTCOME_HANDLED)
    LET req.operation = ODataTypes.WRITE_OP_CREATE
    LET res = runHook(req, FUNCTION WriteTestHooks.hookHandledNone)
    CALL checkStr("EXECUTE handled create without entity is refused", res.outcome,
        ODataTypes.WRITE_OUTCOME_REJECT)
    CALL checkInt("EXECUTE handled create without entity is 500", res.status, 500)
    LET res = runHook(req, FUNCTION WriteTestHooks.hookHandled)
    CALL checkStr("EXECUTE handled create with entity", res.outcome,
        ODataTypes.WRITE_OUTCOME_HANDLED)
    CALL checkTrue("EXECUTE handled create entity passed through", res.entity IS NOT NULL)

    # In BEFORE and AFTER, handled is just continue.
    LET req.phase = ODataTypes.WRITE_PHASE_BEFORE
    LET res = runHook(req, FUNCTION WriteTestHooks.hookHandled)
    CALL checkStr("handled in the BEFORE phase is continue", res.outcome,
        ODataTypes.WRITE_OUTCOME_CONTINUE)
    LET req.phase = ODataTypes.WRITE_PHASE_AFTER
    LET res = runHook(req, FUNCTION WriteTestHooks.hookHandled)
    CALL checkStr("handled in the AFTER phase is continue", res.outcome,
        ODataTypes.WRITE_OUTCOME_CONTINUE)
    CALL ODataWrite.clearHooks()
END FUNCTION

# The hook receives the context intact and can edit the payload in place.
FUNCTION testWriteContext()
    DEFINE req ODataTypes.T_ODataWriteContext
    DEFINE res ODataTypes.T_ODataWriteResult

    CALL ODataWrite.clearHooks()
    LET req.entity = "Orders"
    LET req.phase = ODataTypes.WRITE_PHASE_AFTER
    LET req.operation = ODataTypes.WRITE_OP_REPLACE
    LET req.keyText = "10248"
    LET req.keys[1].name = "OrderID"
    LET req.keys[1].value = "10248"
    LET res = runHook(req, FUNCTION WriteTestHooks.hookEcho)
    CALL checkStr("hook sees the context", res.message, "Orders|after|replace|10248|1")

    LET req.phase = ODataTypes.WRITE_PHASE_BEFORE
    LET req.operation = ODataTypes.WRITE_OP_CREATE
    LET req.payload = util.JSONObject.create()
    LET req.auth.user = "alice"
    LET res = runHook(req, FUNCTION WriteTestHooks.hookStamp)
    CALL checkStr("stamping hook continues", res.outcome,
        ODataTypes.WRITE_OUTCOME_CONTINUE)
    CALL checkStr("payload edited in place by the hook", req.payload.get("CreatedBy"),
        "alice")
    CALL ODataWrite.clearHooks()
END FUNCTION

# Register fn as the default hook for req's entity and phase, then run it.
FUNCTION runHook(
    req ODataTypes.T_ODataWriteContext, fn ODataTypes.T_ODataWriteFunc)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE ok BOOLEAN
    CALL ODataWrite.clearHooks()
    LET ok = ODataWrite.register(req.entity, req.phase, NULL, fn)
    CALL checkTrue("runHook registers", ok)
    RETURN ODataWrite.invoke(req)
END FUNCTION

FUNCTION testErrors()
    DEFINE q ODataTypes.T_ODataQuery
    # unsupported operator -> BadRequest
    LET q = ODataQuery.parse(NULL, "Country xx 'x'", NULL, NULL, NULL, NULL,
        NULL, NULL)
    CALL checkTrue("bad operator -> not ok", NOT q.ok)
    CALL checkStr("bad operator code", q.errorCode, "BadRequest")

    # deferred function -> NotImplemented
    LET q = ODataQuery.parse(NULL, "year(Freight) eq 1", NULL, NULL, NULL, NULL,
        NULL, NULL)
    CALL checkStr("year() -> NotImplemented", q.errorCode, "NotImplemented")

    # arithmetic -> NotImplemented
    LET q = ODataQuery.parse(NULL, "Freight add 1 gt 2", NULL, NULL, NULL, NULL,
        NULL, NULL)
    CALL checkStr("arithmetic -> NotImplemented", q.errorCode, "NotImplemented")

    # unknown property -> provider BadRequest
    CALL checkProviderErr("Orders", "Bogus eq 1", "BadRequest")
END FUNCTION

# $top / $skip must be rejected when they cannot fit in an INTEGER. A value
# above range used to pass the digits-only guard and then silently fail the
# STRING->INTEGER assignment (BDL swallows that conversion error when no
# WHENEVER ANY ERROR is in scope), leaving the option neither honoured nor
# rejected. Boundary + zero-padding cases are pinned so the guard cannot
# regress into rejecting legitimate values either.
FUNCTION testTopSkipBounds()
    DEFINE q ODataTypes.T_ODataQuery

    # --- in range: honoured, value preserved ---
    LET q = ODataQuery.parse(NULL, NULL, "10", NULL, NULL, NULL, NULL, NULL)
    CALL checkTrue("$top=10 accepted", q.ok)
    CALL checkInt("$top=10 value", q.top, 10)

    # INTEGER max is exactly representable and must stay accepted.
    LET q = ODataQuery.parse(NULL, NULL, "2147483647", NULL, NULL, NULL, NULL,
        NULL)
    CALL checkTrue("$top=2147483647 accepted", q.ok)
    CALL checkInt("$top=2147483647 value", q.top, 2147483647)

    # Zero-padded but in range -> still accepted, leading zeros ignored.
    LET q = ODataQuery.parse(NULL, NULL, "0000000005", NULL, NULL, NULL, NULL,
        NULL)
    CALL checkTrue("$top=0000000005 accepted", q.ok)
    CALL checkInt("$top=0000000005 value", q.top, 5)

    # --- out of range: clean 400, never a silent NULL ---
    # One past INTEGER max.
    LET q = ODataQuery.parse(NULL, NULL, "2147483648", NULL, NULL, NULL, NULL,
        NULL)
    CALL checkTrue("$top=2147483648 rejected", NOT q.ok)
    CALL checkStr("$top overflow code", q.errorCode, "BadRequest")
    CALL checkTrue("$top overflow leaves hasTop FALSE", NOT q.hasTop)

    # Same length as INTEGER max but larger (exercises the equal-length compare).
    LET q = ODataQuery.parse(NULL, NULL, "9999999999", NULL, NULL, NULL, NULL,
        NULL)
    CALL checkTrue("$top=9999999999 rejected", NOT q.ok)

    # Far beyond range.
    LET q = ODataQuery.parse(NULL, NULL, "99999999999999999999", NULL, NULL,
        NULL, NULL, NULL)
    CALL checkTrue("$top=99999999999999999999 rejected", NOT q.ok)

    # Zero-padded and out of range -> rejected (padding must not mask the value).
    LET q = ODataQuery.parse(NULL, NULL, "0002147483648", NULL, NULL, NULL,
        NULL, NULL)
    CALL checkTrue("$top=0002147483648 rejected", NOT q.ok)

    # --- $skip shares the guard ---
    LET q = ODataQuery.parse(NULL, NULL, NULL, "2147483647", NULL, NULL, NULL,
        NULL)
    CALL checkTrue("$skip=2147483647 accepted", q.ok)
    CALL checkInt("$skip=2147483647 value", q.skip, 2147483647)

    LET q = ODataQuery.parse(NULL, NULL, NULL, "2147483648", NULL, NULL, NULL,
        NULL)
    CALL checkTrue("$skip=2147483648 rejected", NOT q.ok)
    CALL checkStr("$skip overflow code", q.errorCode, "BadRequest")

    # --- the nested $expand form uses the same guard ---
    LET q = ODataQuery.parse(NULL, NULL, NULL, NULL, NULL, NULL,
        "Orders($top=2147483648)", NULL)
    CALL checkTrue("$expand nested $top overflow rejected", NOT q.ok)
    CALL checkStr("$expand nested $top overflow code", q.errorCode,
        "BadRequest")

    LET q = ODataQuery.parse(NULL, NULL, NULL, NULL, NULL, NULL,
        "Orders($skip=99999999999999999999)", NULL)
    CALL checkTrue("$expand nested $skip overflow rejected", NOT q.ok)
END FUNCTION

# ---------------------------------------------------------------------------
# Harness helpers
# ---------------------------------------------------------------------------

#+ Parse + fetch (+ expand) a collection request and return the result.
FUNCTION runColl(
    entName STRING, pSelect STRING, pFilter STRING, pTop STRING, pSkip STRING,
    pCount STRING, pOrderby STRING, pExpand STRING, pApply STRING)
    RETURNS ODataTypes.T_ODataResult
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE q ODataTypes.T_ODataQuery
    DEFINE r ODataTypes.T_ODataResult
    DEFINE found, eok BOOLEAN
    DEFINE ecode, emsg STRING

    CALL ODataConfig.findEntity(entName) RETURNING ent.*, found
    IF NOT found THEN
        LET r.ok = FALSE
        LET r.errorCode = "NotFound"
        RETURN r
    END IF
    LET q = ODataQuery.parse(pSelect, pFilter, pTop, pSkip, pCount, pOrderby,
        pExpand, pApply)
    IF NOT q.ok THEN
        LET r.ok = FALSE
        LET r.errorCode = q.errorCode
        LET r.errorMessage = q.errorMessage
        RETURN r
    END IF
    IF q.expandRoots.getLength() > 0 THEN
        LET q.selectList = ODataExpand.ensureJoinKeys(ent, q, q.selectList)
    END IF
    LET r = ODataProvider.fetch(ent, q)
    IF r.ok AND q.expandRoots.getLength() > 0 THEN
        CALL ODataExpand.apply(ent, q, r.rows) RETURNING eok, ecode, emsg
    END IF
    RETURN r
END FUNCTION

#+ Assert that a filter against an entity yields a provider error with `code`.
FUNCTION checkProviderErr(entName STRING, pFilter STRING, code STRING)
    DEFINE r ODataTypes.T_ODataResult
    LET r = runColl(entName, NULL, pFilter, NULL, NULL, NULL, NULL, NULL, NULL)
    CALL checkTrue(SFMT("provider error for '%1'", pFilter), NOT r.ok)
    CALL checkStr(SFMT("provider error code for '%1'", pFilter), r.errorCode, code)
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
