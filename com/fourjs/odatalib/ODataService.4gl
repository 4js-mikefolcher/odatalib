################################################################################
# ODataService.4gl
#
# The GAS REST surface for an OData service. Register this module with the web
# service engine and start the processing loop:
#
#     CALL ODataConfig.loadConfigFromFile("northwind.odata")
#     CALL ODataService.register("northwind")
#     CALL ODataService.run()
#
# Endpoints (relative to the GAS service base URL):
#     GET    /                       -> service document (entity-set listing)
#     GET    /$metadata              -> CSDL metadata (application/xml)
#     GET    /{entitySet}            -> entity collection (+ $-query options)
#     GET    /{entitySet}({key})     -> single entity by key
#     POST   /{entitySet}            -> create (201, Location, the new entity)
#     PATCH  /{entitySet}({key})     -> update, merge semantics (204)
#     PUT    /{entitySet}({key})     -> replace (204)
#     DELETE /{entitySet}({key})     -> delete (204)
# The write verbs apply only to entity sets that opt in ("insertable" /
# "updatable" / "deletable" in the .odata) and run the ODataWrite pipeline.
#
# ROUTING (verified on GAS 6.00.01): the literal paths "/" and "/$metadata"
# take precedence over the "/{entitySet}" placeholder. The OData key predicate
# is NOT a separate route — "Customers" and "Customers('ALFKI')" are a single
# path segment, so getEntitySet inspects the captured segment for a "(key)"
# suffix (GAS REST cannot express a "/{set}({key})" template; see history).
################################################################################
PACKAGE com.fourjs.odatalib

IMPORT com
IMPORT util
IMPORT os
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataConfig
IMPORT FGL com.fourjs.odatalib.ODataQuery
IMPORT FGL com.fourjs.odatalib.ODataProvider
IMPORT FGL com.fourjs.odatalib.ODataExpand
IMPORT FGL com.fourjs.odatalib.ODataSerializer
IMPORT FGL com.fourjs.odatalib.ODataError
IMPORT FGL com.fourjs.odatalib.ODataAuth
IMPORT FGL com.fourjs.odatalib.ODataWrite

# OData-Version sent on write responses.
CONSTANT ODATA_VERSION = "4.0"

# Request context (engine keys + headers). Must be PRIVATE modular with the
# plural ATTRIBUTES(WSContext).
PRIVATE DEFINE ctx DICTIONARY ATTRIBUTES(WSContext) OF STRING

# Cached temp path for the streamed $metadata document (written per request,
# read by the engine after getMetadata() returns).
PRIVATE DEFINE m_metadataFile STRING

# ---------------------------------------------------------------------------
# Registration + lifecycle
# ---------------------------------------------------------------------------

#+ Register this module's OData endpoints under the given GAS service name.
#+ Emits a one-time startup warning when no authorizer is registered — the
#+ service is then OPEN (every request allowed), which is almost never what a
#+ public deployment wants. Register an authorizer BEFORE calling register().
PUBLIC FUNCTION register(serviceName STRING)
    # Propagate faults to the caller's exception boundary.
    #
    # WHENEVER is a LEXICAL, module-scoped directive: it governs every source
    # line that follows it in this module, across all later functions. It is
    # placed in the first function on purpose — a module-level placement is a
    # compile error (-6609).
    #
    # ANY ERROR, not ERROR: plain `WHENEVER ERROR` does not cover expression
    # errors (conversion, divide-by-zero), and with NO directive at all those are
    # swallowed in silence — `status` stays 0 and execution continues with a NULL
    # or 0 result. RAISE, not STOP/CONTINUE: without RAISE a fault is handled at
    # its own site (swallowed, or the DVM stopped) and a TRY/CATCH in the CALLING
    # module never sees it, so the boundary in ODataService is inert. All four
    # behaviours measured on 6.00.02; see ODataService.dispatchGet.
    WHENEVER ANY ERROR RAISE

    IF NOT ODataAuth.isEnabled() THEN
        DISPLAY "WARNING [odatalib]: no authorizer registered - the OData service ",
            "is OPEN (all requests allowed, anonymous access). Before any public ",
            "deployment register one (ODataAuth.setAuthorizer / useScopeAuthorizer) ",
            "and serve over HTTPS. See README 'Securing the service'."
    END IF
    CALL com.WebServiceEngine.RegisterRestService(
        "com.fourjs.odatalib.ODataService", serviceName)
END FUNCTION

#+ Run the web service engine processing loop until disconnect / interrupt.
#+
#+ Only -2 (app server disconnected), -4 (Ctrl-C) and -10 (internal error)
#+ terminate the DVM. Per-request / per-connection codes such as -3 (client
#+ connection lost) and other transient values (e.g. the -32 the GAS proxy
#+ returns between requests) are NOT fatal: the DVM keeps serving so the GAS
#+ pool can reuse it. Returning on those churns the pool and starves the
#+ service under load.
PUBLIC FUNCTION run() RETURNS STRING
    DEFINE status INTEGER
    CALL com.WebServiceEngine.Start()
    LET int_flag = FALSE
    WHILE int_flag == FALSE
        LET status = com.WebServiceEngine.ProcessServices(-1)
        CASE status
            WHEN 0
                # request processed
            WHEN -1
                # timeout (not expected with the -1 blocking wait)
            WHEN -2
                RETURN "Disconnected from application server."
            WHEN -4
                RETURN "Server interrupted with Ctrl-C."
            WHEN -10
                RETURN "Internal server error."
            OTHERWISE
                # -3, -9 and other transient/per-connection codes: keep serving.
        END CASE
        IF int_flag THEN
            LET int_flag = FALSE
            EXIT WHILE
        END IF
    END WHILE
    RETURN "Server stopped."
END FUNCTION

# ---------------------------------------------------------------------------
# Endpoints
# ---------------------------------------------------------------------------

#+ Service document: lists the available entity sets.
PUBLIC FUNCTION getServiceDocument()
    ATTRIBUTES(WSGet,
        WSPath = "/",
        WSDescription = "OData service document (entity set listing)")
    RETURNS util.JSONObject ATTRIBUTES(WSMedia = "application/json")
    DEFINE doc util.JSONObject
    DEFINE errNo INTEGER
    TRY
        LET doc = ODataSerializer.buildServiceDocument(serviceBaseUrl())
    CATCH
        LET errNo = status
        CALL ODataError.raise(500, "InternalError",
            SFMT("Could not build the service document (status %1)", errNo))
        RETURN NULL
    END TRY
    RETURN doc
END FUNCTION

#+ CSDL $metadata document.
#+ Streamed raw via WSAttachment (the engine sends the file content verbatim
#+ with Content-Type application/xml). Returning a STRING or BYTE with an XML
#+ media type instead XML-serialises the value, wrapping it in <rv0> (and
#+ base64-encoding a BYTE) — not valid CSDL.
PUBLIC FUNCTION getMetadata()
    ATTRIBUTES(WSGet,
        WSPath = "/$metadata",
        WSDescription = "OData CSDL metadata document")
    RETURNS STRING ATTRIBUTES(WSAttachment, WSMedia = "application/xml")
    DEFINE xml STRING
    DEFINE ch base.Channel
    DEFINE errNo INTEGER

    # NOTE: GAS streams the attachment with Content-Type text/xml (derived from
    # the .xml extension). text/xml is a valid XML media type (RFC 7303) accepted
    # by OData clients incl. Power BI; the body is raw, well-formed CSDL.
    #
    # The channel work is guarded: openFile/writeNoNL raise on a full or
    # read-only temp filesystem, and an unguarded raise here would end the
    # request with no OData body (and can cost the pooled DVM).
    TRY
        LET xml = ODataSerializer.buildMetadata()
        IF m_metadataFile IS NULL THEN
            LET m_metadataFile = os.Path.makeTempName() || ".xml"
        END IF
        LET ch = base.Channel.create()
        CALL ch.openFile(m_metadataFile, "w")
        CALL ch.writeNoNL(xml)
        CALL ch.close()
    CATCH
        LET errNo = status
        CALL ODataError.raise(500, "InternalError",
            SFMT("Could not build the metadata document (status %1)", errNo))
        RETURN NULL
    END TRY
    RETURN m_metadataFile
END FUNCTION

#+ Entity collection with the supported $-query options.
PUBLIC FUNCTION getEntitySet(
    entitySet STRING ATTRIBUTES(WSParam),
    pSelect STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$select"),
    pFilter STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$filter"),
    pTop STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$top"),
    pSkip STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$skip"),
    pCount STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$count"),
    pOrderby STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$orderby"),
    pExpand STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$expand"),
    pApply STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$apply"),
      selectEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24select", WSDescription = "Alias of $select"),
      filterEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24filter", WSDescription = "Alias of $filter"),
      topEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24top", WSDescription = "Alias of $top"),
      skipEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24skip", WSDescription = "Alias of $skip"),
      countEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24count", WSDescription = "Alias of $count"),
      orderbyEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24orderby", WSDescription = "Alias of $orderby"),
      expandEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24expand", WSDescription = "Alias of $expand"),
      applyEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24apply", WSDescription = "Alias of $apply"),
    hScopes STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-Scopes"),
    hUser STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-User"))
    ATTRIBUTES(WSGet,
        WSPath = "/{entitySet}",
        WSDescription = "OData entity collection")
    RETURNS util.JSONObject ATTRIBUTES(WSMedia = "application/json")

    DEFINE isKeyReq BOOLEAN
    DEFINE name, keyVal STRING
    DEFINE sub ODataTypes.T_ODataSubResponse

   # The <name>Encoded parameters accept the percent-encoded spelling of each
   # option (%24top for $top). GWS matches query names literally against WSName
   # and answers 400 before dispatch otherwise. If an option arrives in both
   # spellings, the "$" form wins.
   IF pSelect IS NULL THEN LET pSelect = selectEncoded END IF
   IF pFilter IS NULL THEN LET pFilter = filterEncoded END IF
   IF pTop IS NULL THEN LET pTop = topEncoded END IF
   IF pSkip IS NULL THEN LET pSkip = skipEncoded END IF
   IF pCount IS NULL THEN LET pCount = countEncoded END IF
   IF pOrderby IS NULL THEN LET pOrderby = orderbyEncoded END IF
   IF pExpand IS NULL THEN LET pExpand = expandEncoded END IF
   IF pApply IS NULL THEN LET pApply = applyEncoded END IF

    # Defensive guard if a literal path leaked into the placeholder route.
    IF entitySet == "$metadata" THEN
        CALL ODataError.raiseCode("BadRequest",
            "Use GET /$metadata with an XML accept header")
        RETURN NULL
    END IF

    # A single OData segment is either "Set" (collection) or "Set(key)" (entity).
    CALL splitEntityKey(entitySet) RETURNING name, keyVal, isKeyReq

    # All request handling runs through the shared, non-raising core; the direct
    # GET maps an error outcome onto SetRestError (so the HTTP envelope carries
    # the status), while $batch echoes the same outcome inside its response body.
    CALL dispatchGet(name, keyVal, isKeyReq,
            pSelect, pFilter, pTop, pSkip, pCount, pOrderby, pExpand, pApply,
            hScopes, hUser, serviceBaseUrl())
        RETURNING sub.*
    IF sub.status >= 400 THEN
        CALL ODataError.raise(sub.status, sub.code, sub.message)
        RETURN NULL
    END IF
    RETURN sub.body
END FUNCTION

#+ `/{entitySet}/$count` — the bare match count as text/plain (e.g. "856"),
#+ honouring $filter. Distinct from the $count=true collection annotation.
PUBLIC FUNCTION getEntityCount(
    entitySet STRING ATTRIBUTES(WSParam),
    pFilter STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$filter"),
      filterEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24filter", WSDescription = "Alias of $filter"),
    hScopes STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-Scopes"),
    hUser STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-User"))
    ATTRIBUTES(WSGet,
        WSPath = "/{entitySet}/$count",
        WSDescription = "OData entity count")
    RETURNS STRING ATTRIBUTES(WSMedia = "text/plain")
    DEFINE name, keyVal STRING
    DEFINE isKeyReq BOOLEAN
    DEFINE sub ODataTypes.T_ODataSubResponse

   # %24filter alias; see getEntitySet.
   IF pFilter IS NULL THEN LET pFilter = filterEncoded END IF

    CALL splitEntityKey(entitySet) RETURNING name, keyVal, isKeyReq
    IF isKeyReq THEN
        CALL ODataError.raiseCode("BadRequest",
            "$count applies to a collection, not a single entity")
        RETURN NULL
    END IF
    # Reuse the shared core: a count-only fetch (top=0, $count=true) — gives auth,
    # entity resolution and the filtered count, returned as the @odata.count value.
    CALL dispatchGet(name, NULL, FALSE,
            NULL, pFilter, "0", NULL, "true", NULL, NULL, NULL,
            hScopes, hUser, serviceBaseUrl())
        RETURNING sub.*
    IF sub.status >= 400 THEN
        CALL ODataError.raise(sub.status, sub.code, sub.message)
        RETURN NULL
    END IF
    # get() pads a JSON NUMBER with a trailing ".0"; $count must be a bare integer.
    RETURN stripDotZero(sub.body.get("@odata.count"))
END FUNCTION

#+ `/{entitySet}({key})/{navProp}` — navigation traversal: the related set
#+ (to-many → collection, to-one → single entity), with the full query-option
#+ set applied to the related result.
PUBLIC FUNCTION getNavigation(
    entitySet STRING ATTRIBUTES(WSParam),
    navProp STRING ATTRIBUTES(WSParam),
    pSelect STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$select"),
    pFilter STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$filter"),
    pTop STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$top"),
    pSkip STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$skip"),
    pCount STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$count"),
    pOrderby STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$orderby"),
    pExpand STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$expand"),
    pApply STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "$apply"),
      selectEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24select", WSDescription = "Alias of $select"),
      filterEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24filter", WSDescription = "Alias of $filter"),
      topEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24top", WSDescription = "Alias of $top"),
      skipEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24skip", WSDescription = "Alias of $skip"),
      countEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24count", WSDescription = "Alias of $count"),
      orderbyEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24orderby", WSDescription = "Alias of $orderby"),
      expandEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24expand", WSDescription = "Alias of $expand"),
      applyEncoded STRING ATTRIBUTES(WSQuery, WSOptional, WSName = "%24apply", WSDescription = "Alias of $apply"),
    hScopes STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-Scopes"),
    hUser STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-User"))
    ATTRIBUTES(WSGet,
        WSPath = "/{entitySet}/{navProp}",
        WSDescription = "OData navigation property traversal")
    RETURNS util.JSONObject ATTRIBUTES(WSMedia = "application/json")
    DEFINE name, keyVal STRING
    DEFINE isKeyReq BOOLEAN
    DEFINE sub ODataTypes.T_ODataSubResponse

   # %24 aliases of the eight options; see getEntitySet.
   IF pSelect IS NULL THEN LET pSelect = selectEncoded END IF
   IF pFilter IS NULL THEN LET pFilter = filterEncoded END IF
   IF pTop IS NULL THEN LET pTop = topEncoded END IF
   IF pSkip IS NULL THEN LET pSkip = skipEncoded END IF
   IF pCount IS NULL THEN LET pCount = countEncoded END IF
   IF pOrderby IS NULL THEN LET pOrderby = orderbyEncoded END IF
   IF pExpand IS NULL THEN LET pExpand = expandEncoded END IF
   IF pApply IS NULL THEN LET pApply = applyEncoded END IF

    CALL splitEntityKey(entitySet) RETURNING name, keyVal, isKeyReq
    CALL dispatchNavigation(name, keyVal, isKeyReq, navProp,
            pSelect, pFilter, pTop, pSkip, pCount, pOrderby, pExpand, pApply,
            hScopes, hUser, serviceBaseUrl())
        RETURNING sub.*
    IF sub.status >= 400 THEN
        CALL ODataError.raise(sub.status, sub.code, sub.message)
        RETURN NULL
    END IF
    RETURN sub.body
END FUNCTION

# ---------------------------------------------------------------------------
# Write endpoints (insert / update / replace / delete)
#
# All four share the single-segment route of the GET functions, so the key stays
# inside the segment ("Customers('ALFKI')"). Success statuses are static per
# function (WSRetCode); an error is raised with SetRestError, which overrides
# them (verified: a 400 from a function declared 201). PATCH cannot return a body
# (the compiler rejects it), so it answers 204; that is a valid answer to
# "Prefer: return=minimal" and the spec lets a service ignore any preference.
# PATCH needs a GAS whose dispatcher passes it through (6.00.05 does; 6.00.01
# and 7.00.00 answer 501 before reaching the program). Known limit: a 405 cannot
# carry an Allow header (BDL cannot attach one to an error response), so the
# allowed methods are listed in the error message instead.
# ---------------------------------------------------------------------------

#+ Create an entity (OData insert): 201 with the stored entity, Location and
#+ OData-EntityId.
PUBLIC FUNCTION createEntity(
    entitySet STRING ATTRIBUTES(WSParam),
    body util.JSONObject,
    hScopes STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-Scopes"),
    hUser STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-User"))
    ATTRIBUTES(WSPost,
        WSPath = "/{entitySet}",
        WSRetCode = "201",
        WSDescription = "Create an entity (OData insert)")
    RETURNS (util.JSONObject ATTRIBUTES(WSMedia = "application/json"),
        STRING ATTRIBUTES(WSHeader, WSName = "Location"),
        STRING ATTRIBUTES(WSHeader, WSName = "OData-EntityId"),
        STRING ATTRIBUTES(WSHeader, WSName = "OData-Version"))
    DEFINE name, keyVal STRING
    DEFINE isKeyReq BOOLEAN
    DEFINE sub ODataTypes.T_ODataSubResponse

    CALL splitEntityKey(entitySet) RETURNING name, keyVal, isKeyReq
    CALL dispatchWrite(ODataTypes.WRITE_OP_CREATE, name, keyVal, isKeyReq, body,
            hScopes, hUser, serviceBaseUrl())
        RETURNING sub.*
    IF sub.status >= 400 THEN
        CALL ODataError.raiseTarget(sub.status, sub.code, sub.message, sub.target)
        RETURN NULL, NULL, NULL, NULL
    END IF
    RETURN sub.body, sub.location, sub.location, ODATA_VERSION
END FUNCTION

#+ Update an entity (OData PATCH): the properties in the body are changed, the
#+ rest are left alone. 204 on success.
PUBLIC FUNCTION patchEntity(
    entitySet STRING ATTRIBUTES(WSParam),
    body util.JSONObject,
    hScopes STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-Scopes"),
    hUser STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-User"))
    ATTRIBUTES(WSPatch,
        WSPath = "/{entitySet}",
        WSRetCode = "204",
        WSDescription = "Update an entity (OData PATCH, merge)")
    RETURNS (STRING ATTRIBUTES(WSHeader, WSName = "OData-Version"))
    RETURN writeNoContent(ODataTypes.WRITE_OP_UPDATE, entitySet, body, hScopes, hUser)
END FUNCTION

#+ Replace an entity (OData PUT): the properties the body leaves out are set to
#+ NULL. 204 on success.
PUBLIC FUNCTION replaceEntity(
    entitySet STRING ATTRIBUTES(WSParam),
    body util.JSONObject,
    hScopes STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-Scopes"),
    hUser STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-User"))
    ATTRIBUTES(WSPut,
        WSPath = "/{entitySet}",
        WSRetCode = "204",
        WSDescription = "Replace an entity (OData PUT)")
    RETURNS (STRING ATTRIBUTES(WSHeader, WSName = "OData-Version"))
    RETURN writeNoContent(ODataTypes.WRITE_OP_REPLACE, entitySet, body, hScopes, hUser)
END FUNCTION

#+ Delete an entity (OData DELETE). 204 on success.
PUBLIC FUNCTION deleteEntity(
    entitySet STRING ATTRIBUTES(WSParam),
    hScopes STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-Scopes"),
    hUser STRING ATTRIBUTES(WSHeader, WSOptional, WSName = "X-OData-User"))
    ATTRIBUTES(WSDelete,
        WSPath = "/{entitySet}",
        WSRetCode = "204",
        WSDescription = "Delete an entity (OData DELETE)")
    RETURNS (STRING ATTRIBUTES(WSHeader, WSName = "OData-Version"))
    DEFINE nobody util.JSONObject
    RETURN writeNoContent(ODataTypes.WRITE_OP_DELETE, entitySet, nobody, hScopes, hUser)
END FUNCTION

#+ Shared body of PATCH / PUT / DELETE: run the write and answer 204 (returning
#+ the OData-Version header value) or raise the error.
PRIVATE FUNCTION writeNoContent(
    operation STRING, entitySet STRING, body util.JSONObject,
    hScopes STRING, hUser STRING) RETURNS STRING
    DEFINE name, keyVal STRING
    DEFINE isKeyReq BOOLEAN
    DEFINE sub ODataTypes.T_ODataSubResponse

    CALL splitEntityKey(entitySet) RETURNING name, keyVal, isKeyReq
    CALL dispatchWrite(operation, name, keyVal, isKeyReq, body,
            hScopes, hUser, serviceBaseUrl())
        RETURNING sub.*
    IF sub.status >= 400 THEN
        CALL ODataError.raiseTarget(sub.status, sub.code, sub.message, sub.target)
        RETURN NULL
    END IF
    RETURN ODATA_VERSION
END FUNCTION

# ---------------------------------------------------------------------------
# Shared request core (non-raising) — used by the direct GET and by $batch
# ---------------------------------------------------------------------------

#+ Exception boundary around the GET core.
#+
#+ Everything below this point parses client-controlled strings ($filter,
#+ $orderby, $expand, $apply, key predicates) and then talks to a driver. A
#+ defect there must not escape as an untrapped runtime fault: the engine would
#+ end the request without an OData body, and the DVM can be lost with it —
#+ which on GAS costs the whole pooled process, not just this call. The CATCH
#+ maps any such fault onto a normal 500 sub-response, so a direct GET renders
#+ it through SetRestError and a $batch echoes it in the response array.
#+
#+ Scope of the net (measured on 6.00.02, not assumed): TRY/CATCH DOES trap
#+ conversion (-1215) and divide-by-zero (-1202) here even though no WHENEVER
#+ directive is in scope, because a TRY block suspends the (absent) WHENEVER
#+ handler and routes the error to CATCH. It does NOT trap an array-bounds
#+ violation (-1326) — that terminates the program even with
#+ `WHENEVER ANY ERROR RAISE` active, so it cannot be recovered here. Index
#+ checking in the parsers therefore still matters; this is a safety net, not a
#+ substitute for it.
PRIVATE FUNCTION dispatchGet(
    name STRING, keyVal STRING, isKeyReq BOOLEAN,
    pSelect STRING, pFilter STRING, pTop STRING, pSkip STRING, pCount STRING,
    pOrderby STRING, pExpand STRING, pApply STRING,
    hScopes STRING, hUser STRING, baseUrl STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE sub ODataTypes.T_ODataSubResponse
    DEFINE errNo INTEGER
    TRY
        LET sub = dispatchGetCore(name, keyVal, isKeyReq,
            pSelect, pFilter, pTop, pSkip, pCount, pOrderby, pExpand, pApply,
            hScopes, hUser, baseUrl)
    CATCH
        # Capture `status` FIRST: it is reset by the next non-assignment
        # statement, so reading it after any other call loses the error number.
        LET errNo = status
        RETURN subErr(500, "InternalError",
            SFMT("Unhandled error serving '%1' (status %2)", name, errNo))
    END TRY
    RETURN sub
END FUNCTION

#+ Handle one GET request (collection / key lookup) and RETURN its outcome
#+ instead of raising it: (status, errorCode, errorMessage, body). On success
#+ body is the payload JSON and status is 200; on failure body is the OData
#+ error envelope and status is the mapped HTTP code. This is the single source
#+ of truth for request handling — getEntitySet and batch() both call it.
PRIVATE FUNCTION dispatchGetCore(
    name STRING, keyVal STRING, isKeyReq BOOLEAN,
    pSelect STRING, pFilter STRING, pTop STRING, pSkip STRING, pCount STRING,
    pOrderby STRING, pExpand STRING, pApply STRING,
    hScopes STRING, hUser STRING, baseUrl STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE q ODataTypes.T_ODataQuery
    DEFINE result ODataTypes.T_ODataResult
    DEFINE authRes ODataTypes.T_ODataAuthResult
    DEFINE authCtx ODataTypes.T_ODataAuthContext
    DEFINE nextLink STRING
    DEFINE keyParts DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart
    DEFINE resp util.JSONObject
    DEFINE eok BOOLEAN
    DEFINE ecode, emsg STRING
    DEFINE lamOk BOOLEAN
    DEFINE lamStatus INTEGER
    DEFINE lamMsg STRING

    # Authorization hook (no-op when no authorizer is registered). Checked on the
    # requested name before existence is confirmed, so denial does not reveal
    # which entity sets exist.
    LET authCtx = buildAuthContext(name, "read", keyVal, hScopes, hUser)
    LET authRes = ODataAuth.authorize(authCtx)
    IF NOT authRes.allowed THEN
        IF authRes.status == 401 THEN
            RETURN subErr(401, "Unauthorized",
                NVL(authRes.message, "Authentication required"))
        END IF
        RETURN subErr(403, "Forbidden", NVL(authRes.message, "Access denied"))
    END IF

    CALL ODataConfig.findEntity(name) RETURNING ent.*, found
    IF NOT found THEN
        RETURN subErrCode("NotFound", SFMT("Entity set '%1' not found", name))
    END IF

    # --- single entity by key -------------------------------------------------
    IF isKeyReq THEN
        IF pApply IS NOT NULL AND pApply.getLength() > 0 THEN
            RETURN subErrCode("BadRequest",
                "$apply is not applicable to a single-entity (key) request")
        END IF
        CALL parseKeyPredicate(keyVal) RETURNING keyParts
        LET result = ODataProvider.fetchByKeys(ent, keyParts)
        IF NOT result.ok THEN
            RETURN subErrCode(result.errorCode, result.errorMessage)
        END IF
        # $expand on a single entity (other options are not applied to a key get).
        IF pExpand IS NOT NULL AND pExpand.getLength() > 0 THEN
            LET q = ODataQuery.parse(NULL, NULL, NULL, NULL, NULL, NULL, pExpand, NULL)
            IF NOT q.ok THEN
                RETURN subErrCode(q.errorCode, q.errorMessage)
            END IF
            CALL ODataExpand.applyAuthorized(ent, q, result.rows, authCtx)
                RETURNING eok, ecode, emsg
            IF NOT eok THEN
                RETURN subErrCode(ecode, emsg)
            END IF
        END IF
        LET resp = ODataSerializer.buildEntity(baseUrl, name, result)
        IF resp IS NULL THEN
            RETURN subErrCode("NotFound",
                SFMT("No %1 with key '%2'", name, keyVal))
        END IF
        RETURN subOk(resp)
    END IF

    # --- entity collection ----------------------------------------------------
    # $apply (aggregation) reshapes the result, so it cannot be combined with
    # $select/$expand/top-level $filter; pre-aggregation filtering uses the
    # in-pipeline filter(...) instead.
    IF pApply IS NOT NULL AND pApply.getLength() > 0 THEN
        IF (pSelect IS NOT NULL AND pSelect.getLength() > 0)
            OR (pExpand IS NOT NULL AND pExpand.getLength() > 0)
            OR (pFilter IS NOT NULL AND pFilter.getLength() > 0) THEN
            RETURN subErrCode("NotImplemented",
                "$apply cannot be combined with $select, $expand or $filter; use the in-pipeline filter(...) transformation")
        END IF
    END IF

    LET q = ODataQuery.parse(
        pSelect, pFilter, pTop, pSkip, pCount, pOrderby, pExpand, pApply)
    IF NOT q.ok THEN
        RETURN subErrCode(q.errorCode, q.errorMessage)
    END IF

    # Authorize navigation targets reached by a $filter lambda (any()/all()),
    # including those inside an $apply filter(...). Unlike $expand (denied target
    # silently omitted), a denied lambda target rejects the request: it is an
    # inference channel over the target's columns, so we cannot just drop it.
    CALL ODataAuth.authorizeFilterNav(ent, q, authCtx)
        RETURNING lamOk, lamStatus, lamMsg
    IF NOT lamOk THEN
        IF lamStatus == 401 THEN
            RETURN subErr(401, "Unauthorized", NVL(lamMsg, "Authentication required"))
        END IF
        RETURN subErr(403, "Forbidden", NVL(lamMsg, "Access denied"))
    END IF

    # Make sure the navigation join keys are fetched even under a narrow $select.
    IF q.expandRoots.getLength() > 0 THEN
        LET q.selectList = ODataExpand.ensureJoinKeys(ent, q, q.selectList)
    END IF

    LET result = ODataProvider.fetch(ent, q)
    IF NOT result.ok THEN
        RETURN subErrCode(result.errorCode, result.errorMessage)
    END IF

    IF q.expandRoots.getLength() > 0 THEN
        CALL ODataExpand.applyAuthorized(ent, q, result.rows, authCtx)
            RETURNING eok, ecode, emsg
        IF NOT eok THEN
            RETURN subErrCode(ecode, emsg)
        END IF
    END IF

    IF result.hasMore THEN
        LET nextLink = buildNextLink(baseUrl, name,
            q.skip + result.rows.getLength(),
            pSelect, pFilter, pOrderby, pCount, pExpand)
    END IF

    RETURN subOk(ODataSerializer.buildCollection(
        baseUrl, name, result, q.wantCount, nextLink))
END FUNCTION

#+ A success sub-response (HTTP 200) carrying the payload.
PRIVATE FUNCTION subOk(body util.JSONObject) RETURNS ODataTypes.T_ODataSubResponse
    DEFINE r ODataTypes.T_ODataSubResponse
    LET r.status = 200
    LET r.body = body
    RETURN r
END FUNCTION

#+ An error sub-response with an explicit HTTP status; body is the OData error
#+ envelope object so it can be echoed inside a batch response.
PRIVATE FUNCTION subErr(status INTEGER, code STRING, message STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE none STRING
    LET none = NULL
    RETURN subErrTarget(status, code, message, none)
END FUNCTION

#+ An error sub-response whose HTTP status is derived from the framework code.
PRIVATE FUNCTION subErrCode(code STRING, message STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    RETURN subErr(ODataError.httpStatusFor(code), code, message)
END FUNCTION

#+ An error sub-response that also names the property at fault (the OData error
#+ "target"); a NULL target gives the plain {code, message} envelope.
PRIVATE FUNCTION subErrTarget(
    status INTEGER, code STRING, message STRING, target STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE r ODataTypes.T_ODataSubResponse
    DEFINE err util.JSONObject
    LET r.status = status
    LET r.code = code
    LET r.message = message
    LET err = util.JSONObject.create()
    CALL err.put("code", code)
    CALL err.put("message", message)
    IF target IS NOT NULL AND target.getLength() > 0 THEN
        LET r.target = target
        CALL err.put("target", target)
    END IF
    LET r.body = util.JSONObject.create()
    CALL r.body.put("error", err)
    RETURN r
END FUNCTION

#+ Exception boundary around the write core, as dispatchGet is for reads. The
#+ pipeline (ODataWrite.execute) has its own boundary that rolls the transaction
#+ back; this one covers what happens before it (authorization, key parsing).
PRIVATE FUNCTION dispatchWrite(
    operation STRING, name STRING, keyVal STRING, isKeyReq BOOLEAN,
    body util.JSONObject, hScopes STRING, hUser STRING, baseUrl STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE sub ODataTypes.T_ODataSubResponse
    DEFINE errNo INTEGER
    TRY
        LET sub = dispatchWriteCore(operation, name, keyVal, isKeyReq, body,
            hScopes, hUser, baseUrl)
    CATCH
        LET errNo = status
        RETURN subErr(500, "InternalError",
            SFMT("Unhandled error writing '%1' (status %2)", name, errNo))
    END TRY
    RETURN sub
END FUNCTION

#+ Handle one write request and RETURN its outcome instead of raising it, like
#+ dispatchGetCore: authorize (create / update / delete), find the entity set,
#+ then hand over to ODataWrite.execute, which gates the method, checks the
#+ preconditions, validates the body and runs the transaction. A success is
#+ 201 with the new entity and its Location (create) or 204 with no body.
PRIVATE FUNCTION dispatchWriteCore(
    operation STRING, name STRING, keyVal STRING, isKeyReq BOOLEAN,
    body util.JSONObject, hScopes STRING, hUser STRING, baseUrl STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE ent ODataTypes.T_ODataEntity
    DEFINE found BOOLEAN
    DEFINE authCtx ODataTypes.T_ODataAuthContext
    DEFINE authRes ODataTypes.T_ODataAuthResult
    DEFINE wr ODataTypes.T_ODataWriteRequest
    DEFINE outcome ODataTypes.T_ODataWriteOutcome
    DEFINE result ODataTypes.T_ODataResult
    DEFINE sub ODataTypes.T_ODataSubResponse
    DEFINE authOp, msg STRING

    # Authorization first, on the requested name, so a denial does not reveal
    # which entity sets exist. PATCH and PUT are both "update".
    CASE operation
        WHEN ODataTypes.WRITE_OP_CREATE
            LET authOp = "create"
        WHEN ODataTypes.WRITE_OP_DELETE
            LET authOp = "delete"
        OTHERWISE
            LET authOp = "update"
    END CASE
    LET authCtx = buildAuthContext(name, authOp, keyVal, hScopes, hUser)
    LET authRes = ODataAuth.authorize(authCtx)
    IF NOT authRes.allowed THEN
        IF authRes.status == 401 THEN
            RETURN subErr(401, "Unauthorized",
                NVL(authRes.message, "Authentication required"))
        END IF
        RETURN subErr(403, "Forbidden", NVL(authRes.message, "Access denied"))
    END IF

    CALL ODataConfig.findEntity(name) RETURNING ent.*, found
    IF NOT found THEN
        RETURN subErrCode("NotFound", SFMT("Entity set '%1' not found", name))
    END IF

    LET wr.operation = operation
    LET wr.isKeyReq = isKeyReq
    LET wr.keyText = keyVal
    IF isKeyReq THEN
        LET wr.keyParts = parseKeyPredicate(keyVal)
    END IF
    LET wr.body = body
    LET wr.ifMatch = headerValue("If-Match")
    LET wr.ifNoneMatch = headerValue("If-None-Match")
    LET wr.auth = authCtx

    LET outcome = ODataWrite.execute(ent, wr)
    IF NOT outcome.ok THEN
        LET msg = outcome.message
        IF outcome.allow IS NOT NULL THEN
            # A 405 should carry an Allow header; BDL cannot attach one to an
            # error response, so the allowed methods go into the message.
            LET msg = msg || ". Allowed methods: " || outcome.allow
        END IF
        LET sub = subErrTarget(outcome.status, outcome.code, msg, outcome.target)
        LET sub.allow = outcome.allow
        RETURN sub
    END IF

    IF operation == ODataTypes.WRITE_OP_CREATE THEN
        LET result.ok = TRUE
        LET result.rows = util.JSONArray.create()
        CALL result.rows.put(1, outcome.entity)
        LET sub.status = 201
        LET sub.body = ODataSerializer.buildEntity(baseUrl, name, result)
        LET sub.location = entityUrl(baseUrl, ent, outcome.keys)
        RETURN sub
    END IF
    LET sub.status = 204
    RETURN sub
END FUNCTION

#+ Exception boundary around the navigation core — see dispatchGet for what
#+ TRY/CATCH does and does not trap here.
PRIVATE FUNCTION dispatchNavigation(
    parentName STRING, keyVal STRING, isKeyReq BOOLEAN, navProp STRING,
    pSelect STRING, pFilter STRING, pTop STRING, pSkip STRING, pCount STRING,
    pOrderby STRING, pExpand STRING, pApply STRING,
    hScopes STRING, hUser STRING, baseUrl STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE sub ODataTypes.T_ODataSubResponse
    DEFINE errNo INTEGER
    TRY
        LET sub = dispatchNavigationCore(parentName, keyVal, isKeyReq, navProp,
            pSelect, pFilter, pTop, pSkip, pCount, pOrderby, pExpand, pApply,
            hScopes, hUser, baseUrl)
    CATCH
        LET errNo = status
        RETURN subErr(500, "InternalError",
            SFMT("Unhandled error traversing '%1/%2' (status %3)",
                parentName, navProp, errNo))
    END TRY
    RETURN sub
END FUNCTION

#+ Navigation traversal core: resolve the parent key's join value, then read the
#+ related set on the target with a synthesized "toProp eq <value>" filter AND-ed
#+ with the client's options. to-many -> collection; to-one -> single entity.
PRIVATE FUNCTION dispatchNavigationCore(
    parentName STRING, keyVal STRING, isKeyReq BOOLEAN, navProp STRING,
    pSelect STRING, pFilter STRING, pTop STRING, pSkip STRING, pCount STRING,
    pOrderby STRING, pExpand STRING, pApply STRING,
    hScopes STRING, hUser STRING, baseUrl STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE parentEnt, tgt ODataTypes.T_ODataEntity
    DEFINE nav ODataTypes.T_ODataNavigation
    DEFINE authCtx ODataTypes.T_ODataAuthContext
    DEFINE authRes ODataTypes.T_ODataAuthResult
    DEFINE found BOOLEAN
    DEFINE keyParts DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart
    DEFINE pres ODataTypes.T_ODataResult
    DEFINE prow, entObj util.JSONObject
    DEFINE arr util.JSONArray
    DEFINE lit, combined STRING
    DEFINE sub ODataTypes.T_ODataSubResponse

    IF NOT isKeyReq THEN
        RETURN subErrCode("BadRequest",
            SFMT("Navigation '%1' requires a key, e.g. %2(<key>)/%1",
                navProp, parentName))
    END IF

    # Authorise the parent entity (the target is authorised by dispatchGet below).
    LET authCtx = buildAuthContext(parentName, "read", keyVal, hScopes, hUser)
    LET authRes = ODataAuth.authorize(authCtx)
    IF NOT authRes.allowed THEN
        IF authRes.status == 401 THEN
            RETURN subErr(401, "Unauthorized",
                NVL(authRes.message, "Authentication required"))
        END IF
        RETURN subErr(403, "Forbidden", NVL(authRes.message, "Access denied"))
    END IF

    CALL ODataConfig.findEntity(parentName) RETURNING parentEnt.*, found
    IF NOT found THEN
        RETURN subErrCode("NotFound",
            SFMT("Entity set '%1' not found", parentName))
    END IF
    CALL ODataConfig.findNavigation(parentEnt, navProp) RETURNING nav.*, found
    IF NOT found THEN
        RETURN subErrCode("NotFound",
            SFMT("'%1' has no navigation property '%2'", parentName, navProp))
    END IF
    IF nav.on.getLength() != 1 THEN
        RETURN subErrCode("NotImplemented",
            SFMT("Composite-key navigation '%1' is not supported", navProp))
    END IF
    CALL ODataConfig.findEntity(nav.target) RETURNING tgt.*, found
    IF NOT found THEN
        RETURN subErrCode("InternalError",
            SFMT("Navigation target '%1' is not a declared entity", nav.target))
    END IF

    # Read the parent row to obtain the local join-key value.
    CALL parseKeyPredicate(keyVal) RETURNING keyParts
    LET pres = ODataProvider.fetchByKeys(parentEnt, keyParts)
    IF NOT pres.ok THEN
        RETURN subErrCode(pres.errorCode, pres.errorMessage)
    END IF
    IF pres.rows.getLength() == 0 THEN
        RETURN subErrCode("NotFound",
            SFMT("No %1 with key '%2'", parentName, keyVal))
    END IF
    LET prow = pres.rows.get(1)

    LET lit = litForValue(tgt, nav.on[1].toProp, prow.get(nav.on[1].fromProp))
    LET combined = SFMT("%1 eq %2", nav.on[1].toProp, lit)
    IF pFilter IS NOT NULL AND pFilter.getLength() > 0 THEN
        LET combined = SFMT("(%1) and (%2)", combined, pFilter)
    END IF

    # Read the related set on the target (dispatchGet auths the target + applies
    # all the client's query options on top of the navigation constraint).
    CALL dispatchGet(nav.target, NULL, FALSE,
            pSelect, combined, pTop, pSkip, pCount, pOrderby, pExpand, pApply,
            hScopes, hUser, baseUrl)
        RETURNING sub.*
    IF sub.status >= 400 THEN
        RETURN sub
    END IF
    IF nav.kind == "many" THEN
        RETURN sub                          # collection envelope (#target)
    END IF

    # to-one: reshape the (<=1 row) collection into a single entity (#target/$entity).
    LET arr = sub.body.get("value")
    IF arr IS NULL OR arr.getLength() == 0 THEN
        RETURN subErrCode("NotFound",
            SFMT("No related %1 for %2('%3')", navProp, parentName, keyVal))
    END IF
    LET entObj = arr.get(1)
    CALL entObj.put("@odata.context",
        SFMT("%1/$metadata#%2/$entity", baseUrl, nav.target))
    RETURN subOk(entObj)
END FUNCTION

#+ Format a parent join value as an OData literal for the synthesized "eq"
#+ filter, by the target join property's type: string/guid -> quoted (with ''
#+ escaping); integer -> trailing ".0" (JSON number padding) stripped; other
#+ numeric/date -> the trimmed value; NULL -> the null literal.
PRIVATE FUNCTION litForValue(
    tgt ODataTypes.T_ODataEntity, propName STRING, rawVal STRING)
    RETURNS STRING
    DEFINE prop ODataTypes.T_ODataProperty
    DEFINE found BOOLEAN
    DEFINE v STRING
    IF rawVal IS NULL THEN
        RETURN "null"
    END IF
    LET v = rawVal.trim()
    CALL ODataConfig.findProperty(tgt, propName) RETURNING prop.*, found
    CASE prop.edmType
        WHEN "Edm.String"
            RETURN SFMT("'%1'", v.replaceAll("'", "''"))
        WHEN "Edm.Guid"
            RETURN SFMT("'%1'", v.replaceAll("'", "''"))
        WHEN "Edm.Int16" RETURN stripDotZero(v)
        WHEN "Edm.Int32" RETURN stripDotZero(v)
        WHEN "Edm.Int64" RETURN stripDotZero(v)
        WHEN "Edm.Byte" RETURN stripDotZero(v)
        WHEN "Edm.SByte" RETURN stripDotZero(v)
    END CASE
    RETURN v
END FUNCTION

#+ Strip a trailing ".0…0" that util.JSONObject.get() pads onto whole NUMBERs,
#+ so an integer join key reads as "10248", not "10248.0".
PRIVATE FUNCTION stripDotZero(v STRING) RETURNS STRING
    DEFINE dot, i INTEGER
    DEFINE allZero BOOLEAN
    LET dot = v.getIndexOf(".", 1)
    IF dot <= 0 THEN
        RETURN v
    END IF
    LET allZero = TRUE
    FOR i = dot + 1 TO v.getLength()
        IF v.getCharAt(i) != "0" THEN
            LET allZero = FALSE
            EXIT FOR
        END IF
    END FOR
    IF allZero THEN
        RETURN v.subString(1, dot - 1)
    END IF
    RETURN v
END FUNCTION

# ---------------------------------------------------------------------------
# $batch (JSON batch, OData v4.01) — read-only: a bundle of independent GETs
# ---------------------------------------------------------------------------

#+ Execute a JSON batch. Each sub-request runs through the same dispatchGet core
#+ as a direct GET; statuses/bodies are echoed per request id and the batch
#+ itself always returns 200 (continue-on-error). JSON batch only — a non-JSON
#+ Content-Type (e.g. multipart/mixed) returns 415.
PUBLIC FUNCTION batch(req ODataTypes.T_ODataBatchRequest)
    ATTRIBUTES(WSPost,
        WSPath = "/$batch",
        WSDescription = "OData JSON batch ($batch)")
    RETURNS util.JSONObject ATTRIBUTES(WSMedia = "application/json")
    DEFINE root, respObj util.JSONObject
    DEFINE responses util.JSONArray
    DEFINE i INTEGER
    DEFINE ctype, mverb STRING
    DEFINE sub ODataTypes.T_ODataSubResponse

    # JSON batch only: reject a multipart/mixed (or other non-JSON) body.
    LET ctype = ctx["Content-Type"]
    IF ctype IS NOT NULL AND ctype.getLength() > 0
        AND ctype.toLowerCase().getIndexOf("json", 1) == 0 THEN
        CALL ODataError.raise(415, "UnsupportedMediaType",
            "$batch requires application/json (JSON batch, OData v4.01); multipart/mixed is not supported")
        RETURN NULL
    END IF

    LET responses = util.JSONArray.create()
    FOR i = 1 TO req.requests.getLength()
        LET mverb = req.requests[i].method
        IF mverb IS NULL OR mverb.toUpperCase() != "GET" THEN
            # only GET sub-requests are supported (no change sets yet).
            LET sub = subErr(405, "MethodNotAllowed",
                SFMT("Method '%1' is not supported inside $batch (only GET); send it directly", mverb))
        ELSE
            CALL dispatchBatchUrl(req.requests[i].url) RETURNING sub.*
        END IF
        LET respObj = util.JSONObject.create()
        CALL respObj.put("id", req.requests[i].id)
        CALL respObj.put("status", sub.status)
        CALL respObj.put("body", sub.body)
        CALL responses.put(responses.getLength() + 1, respObj)
    END FOR

    LET root = util.JSONObject.create()
    CALL root.put("responses", responses)
    RETURN root
END FUNCTION

#+ Exception boundary around one batch sub-request. Guarding each sub-request
#+ individually (rather than the whole batch) keeps one malformed URL from
#+ discarding the sibling responses: the bad entry becomes a 500 inside the
#+ batch array and the remaining sub-requests still run. The URL splitting and
#+ percent-decoding this wraps happen BEFORE dispatchGet's own boundary, so
#+ they would otherwise be unguarded.
PRIVATE FUNCTION dispatchBatchUrl(url STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE sub ODataTypes.T_ODataSubResponse
    DEFINE errNo INTEGER
    TRY
        LET sub = dispatchBatchUrlCore(url)
    CATCH
        LET errNo = status
        RETURN subErr(500, "InternalError",
            SFMT("Unhandled error in batch sub-request (status %1)", errNo))
    END TRY
    RETURN sub
END FUNCTION

#+ Route one batch sub-request URL (service-root-relative) through dispatchGet.
#+ Authorization uses the batch POST's own headers/context.
PRIVATE FUNCTION dispatchBatchUrlCore(url STRING)
    RETURNS ODataTypes.T_ODataSubResponse
    DEFINE pathSeg, queryStr, name, keyVal STRING
    DEFINE isKeyReq BOOLEAN
    DEFINE opts DICTIONARY OF STRING

    CALL splitSubUrl(url) RETURNING pathSeg, queryStr

    # empty path -> service document
    IF pathSeg IS NULL OR pathSeg.getLength() == 0 THEN
        RETURN subOk(ODataSerializer.buildServiceDocument(serviceBaseUrl()))
    END IF
    IF pathSeg == "$metadata" THEN
        RETURN subErrCode("NotImplemented",
            "$metadata is not available inside a $batch; request GET /$metadata directly")
    END IF

    CALL parseQueryOptions(queryStr) RETURNING opts
    CALL splitEntityKey(pathSeg) RETURNING name, keyVal, isKeyReq

    RETURN dispatchGet(name, keyVal, isKeyReq,
        optVal(opts, "$select"), optVal(opts, "$filter"), optVal(opts, "$top"),
        optVal(opts, "$skip"), optVal(opts, "$count"), optVal(opts, "$orderby"),
        optVal(opts, "$expand"), optVal(opts, "$apply"),
        ctx["X-OData-Scopes"], ctx["X-OData-User"], serviceBaseUrl())
END FUNCTION

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

#+ Build the authorization principal for the current request.
#+ Identity is resolved in priority order:
#+   1. Genero Identity Provider via GeneroAccessService delegation, which
#+      injects OIDC_SUB + SCOPES (all granted scopes) into the context after
#+      validating the OAuth2 bearer token  -- the production path.
#+   2. The X-OData-Scopes / X-OData-User WSHeaders -- a dev/testing convenience.
#+   3. The GAS-granted Scope context entry.
#+ The bearer token (if any) comes from Authorization or the forwarded
#+ OIDC_ACCESS_TOKEN.
PRIVATE FUNCTION buildAuthContext(
    entity STRING, operation STRING, key STRING,
    hScopes STRING, hUser STRING)
    RETURNS ODataTypes.T_ODataAuthContext
    DEFINE a ODataTypes.T_ODataAuthContext
    DEFINE gipScopes STRING

    LET a.entity = entity
    LET a.operation = operation
    LET a.key = key

    LET a.token = ctx["Authorization"]
    IF a.token IS NULL THEN
        LET a.token = ctx["OIDC_ACCESS_TOKEN"]
    END IF

    LET a.user = ctx["OIDC_SUB"]
    IF a.user IS NULL THEN
        LET a.user = hUser
    END IF

    # Scopes: GIP SCOPES (comma list) > X-OData-Scopes header > GAS Scope.
    LET gipScopes = ctx["SCOPES"]
    IF gipScopes IS NOT NULL AND gipScopes.getLength() > 0 THEN
        LET a.scope = gipScopes
    ELSE
        IF hScopes IS NOT NULL AND hScopes.getLength() > 0 THEN
            LET a.scope = hScopes
        ELSE
            LET a.scope = ctx["Scope"]
        END IF
    END IF

    RETURN a
END FUNCTION

PRIVATE FUNCTION serviceBaseUrl() RETURNS STRING
    DEFINE u STRING
    LET u = ctx["BaseURL"]
    IF u IS NULL THEN
        RETURN ""
    END IF
    # strip a single trailing slash for clean concatenation
    IF u.getCharAt(u.getLength()) == "/" THEN
        LET u = u.subString(1, u.getLength() - 1)
    END IF
    RETURN u
END FUNCTION

#+ A request header value by name, ignoring case. GAS hands the headers to the
#+ program under the names exactly as the client sent them, so ctx["If-Match"]
#+ misses "if-match"; HTTP header names are case-insensitive, so scan the keys.
PRIVATE FUNCTION headerValue(headerName STRING) RETURNS STRING
    DEFINE names DYNAMIC ARRAY OF STRING
    DEFINE i INTEGER
    LET names = ctx.getKeys()
    FOR i = 1 TO names.getLength()
        IF names[i].toLowerCase() == headerName.toLowerCase() THEN
            RETURN ctx[names[i]]
        END IF
    END FOR
    RETURN NULL
END FUNCTION

#+ The canonical URL of an entity from its key: baseUrl/Set('ALFKI') for a single
#+ key, baseUrl/Set(OrderID=1,ProductID=2) for a composite key. String keys are
#+ single-quoted with ' doubled; every value is percent-encoded.
PRIVATE FUNCTION entityUrl(
    baseUrl STRING, entity ODataTypes.T_ODataEntity,
    keys DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart) RETURNS STRING
    DEFINE buf base.StringBuffer
    DEFINE i INTEGER
    LET buf = base.StringBuffer.create()
    FOR i = 1 TO keys.getLength()
        IF i > 1 THEN
            CALL buf.append(",")
        END IF
        IF keys.getLength() > 1 THEN
            CALL buf.append(keys[i].name)
            CALL buf.append("=")
        END IF
        CALL buf.append(keyLiteral(entity, keys[i]))
    END FOR
    RETURN SFMT("%1/%2(%3)", baseUrl, entity.name, buf.toString())
END FUNCTION

#+ One key value as a URL literal: quoted for a string, bare for a number, a
#+ boolean, a date or a GUID.
PRIVATE FUNCTION keyLiteral(
    entity ODataTypes.T_ODataEntity, part ODataTypes.T_ODataKeyPart) RETURNS STRING
    DEFINE prop ODataTypes.T_ODataProperty
    DEFINE found BOOLEAN
    DEFINE propName, v STRING
    LET propName = part.name
    IF propName IS NULL OR propName.getLength() == 0 THEN
        LET propName = ODataConfig.keyProperties(entity)[1]
    END IF
    CALL ODataConfig.findProperty(entity, propName) RETURNING prop.*, found
    LET v = part.value
    IF prop.edmType IS NULL OR prop.edmType == "Edm.String" THEN
        RETURN "'" || util.Strings.urlEncode(v.replaceAll("'", "''")) || "'"
    END IF
    RETURN util.Strings.urlEncode(v)
END FUNCTION

# ---------------------------------------------------------------------------
# $batch sub-request URL parsing
# ---------------------------------------------------------------------------

#+ Split a service-root-relative sub-request URL into (pathSegment, queryString).
#+ Strips a leading '/'; the path is percent-decoded so an encoded key value
#+ (e.g. Customers(%27ALFKI%27)) reaches splitEntityKey/parseKeyPredicate raw.
#+ The query string is returned still-encoded (parseQueryOptions decodes values).
PRIVATE FUNCTION splitSubUrl(url STRING) RETURNS (STRING, STRING)
    DEFINE p, qs STRING
    DEFINE qpos INTEGER
    IF url IS NULL THEN
        RETURN NULL, NULL
    END IF
    LET p = url.trim()
    WHILE p.getLength() > 0 AND p.getCharAt(1) == "/"
        LET p = p.subString(2, p.getLength())
    END WHILE
    LET qpos = p.getIndexOf("?", 1)
    IF qpos > 0 THEN
        LET qs = p.subString(qpos + 1, p.getLength())
        LET p = p.subString(1, qpos - 1)
    ELSE
        LET qs = NULL
    END IF
    RETURN percentDecode(p), qs
END FUNCTION

#+ Parse a query string ("a=b&c=d") into a name->value dictionary, percent-
#+ decoding each key and value. A bare key (no '=') maps to an empty string.
PRIVATE FUNCTION parseQueryOptions(queryStr STRING) RETURNS DICTIONARY OF STRING
    DEFINE d DICTIONARY OF STRING
    DEFINE st base.StringTokenizer
    DEFINE pair, k, v STRING
    DEFINE eq INTEGER
    IF queryStr IS NULL OR queryStr.getLength() == 0 THEN
        RETURN d
    END IF
    LET st = base.StringTokenizer.create(queryStr, "&")
    WHILE st.hasMoreTokens()
        LET pair = st.nextToken()
        IF pair.getLength() == 0 THEN CONTINUE WHILE END IF
        LET eq = pair.getIndexOf("=", 1)
        IF eq > 0 THEN
            LET k = percentDecode(pair.subString(1, eq - 1))
            LET v = percentDecode(pair.subString(eq + 1, pair.getLength()))
        ELSE
            LET k = percentDecode(pair)
            LET v = ""
        END IF
        IF k.getLength() > 0 THEN
            LET d[k] = v
        END IF
    END WHILE
    RETURN d
END FUNCTION

#+ Dictionary lookup that returns NULL for an absent key (rather than erroring).
PRIVATE FUNCTION optVal(d DICTIONARY OF STRING, key STRING) RETURNS STRING
    IF d.contains(key) THEN
        RETURN d[key]
    END IF
    RETURN NULL
END FUNCTION

#+ Percent-decode a URL component: "%XX" -> byte, "+" -> space. Bytes are appended
#+ via ASCII; multi-byte UTF-8 sequences are reconstructed byte-by-byte (adequate
#+ for the ASCII-dominant OData query charset). An invalid escape is kept literal.
PRIVATE FUNCTION percentDecode(s STRING) RETURNS STRING
    DEFINE buf base.StringBuffer
    DEFINE i, n, hi, lo, code INTEGER
    DEFINE c STRING
    IF s IS NULL THEN
        RETURN NULL
    END IF
    LET buf = base.StringBuffer.create()
    LET n = s.getLength()
    LET i = 1
    WHILE i <= n
        LET c = s.getCharAt(i)
        CASE
            WHEN c == "+"
                CALL buf.append(" ")
            WHEN c == "%" AND i + 2 <= n
                LET hi = hexVal(s.getCharAt(i + 1))
                LET lo = hexVal(s.getCharAt(i + 2))
                IF hi >= 0 AND lo >= 0 THEN
                    LET code = hi * 16 + lo
                    CALL buf.append(ASCII code)
                    LET i = i + 2
                ELSE
                    CALL buf.append(c)
                END IF
            OTHERWISE
                CALL buf.append(c)
        END CASE
        LET i = i + 1
    END WHILE
    RETURN buf.toString()
END FUNCTION

#+ Hex digit value 0-15, or -1 if not a hex digit.
PRIVATE FUNCTION hexVal(c STRING) RETURNS INTEGER
    CASE c
        WHEN "0" RETURN 0
        WHEN "1" RETURN 1
        WHEN "2" RETURN 2
        WHEN "3" RETURN 3
        WHEN "4" RETURN 4
        WHEN "5" RETURN 5
        WHEN "6" RETURN 6
        WHEN "7" RETURN 7
        WHEN "8" RETURN 8
        WHEN "9" RETURN 9
        WHEN "a" RETURN 10
        WHEN "A" RETURN 10
        WHEN "b" RETURN 11
        WHEN "B" RETURN 11
        WHEN "c" RETURN 12
        WHEN "C" RETURN 12
        WHEN "d" RETURN 13
        WHEN "D" RETURN 13
        WHEN "e" RETURN 14
        WHEN "E" RETURN 14
        WHEN "f" RETURN 15
        WHEN "F" RETURN 15
    END CASE
    RETURN -1
END FUNCTION

#+ Split a single OData path segment into entity-set name + the raw key
#+ predicate (the text between the parentheses, NOT unquoted/parsed here).
#+ "Customers"                 -> ("Customers", NULL, FALSE)
#+ "Customers('ALFKI')"        -> ("Customers", "'ALFKI'", TRUE)
#+ "Orders(10248)"             -> ("Orders", "10248", TRUE)
#+ "OrderDetails(OrderID=10248,ProductID=11)"
#+                             -> ("OrderDetails", "OrderID=10248,ProductID=11", TRUE)
PRIVATE FUNCTION splitEntityKey(seg STRING)
    RETURNS (STRING, STRING, BOOLEAN)
    DEFINE lp INTEGER
    IF seg IS NULL OR seg.getLength() == 0 THEN
        RETURN seg, NULL, FALSE
    END IF
    LET lp = seg.getIndexOf("(", 1)
    IF lp > 1 AND seg.getCharAt(seg.getLength()) == ")" THEN
        RETURN seg.subString(1, lp - 1),
            seg.subString(lp + 1, seg.getLength() - 1),
            TRUE
    END IF
    RETURN seg, NULL, FALSE
END FUNCTION

#+ Parse the raw key predicate into ordered key parts. Each comma-separated
#+ segment is either "Name=value" (named, required for composite keys) or a bare
#+ "value" (the unnamed single-key form). Values are unquoted. Commas and '='
#+ inside single-quoted values are respected.
PRIVATE FUNCTION parseKeyPredicate(inner STRING)
    RETURNS DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart
    DEFINE parts DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart
    DEFINE segs DYNAMIC ARRAY OF STRING
    DEFINE i, eq, n INTEGER
    DEFINE seg STRING
    IF inner IS NULL OR inner.getLength() == 0 THEN
        RETURN parts
    END IF
    CALL splitTopLevel(inner) RETURNING segs
    FOR i = 1 TO segs.getLength()
        LET seg = segs[i].trim()
        LET eq = indexOfUnquoted(seg, "=")
        LET n = parts.getLength() + 1
        IF eq > 0 THEN
            LET parts[n].name = seg.subString(1, eq - 1).trim()
            LET parts[n].value =
                unquoteKey(seg.subString(eq + 1, seg.getLength()).trim())
        ELSE
            LET parts[n].name = ""
            LET parts[n].value = unquoteKey(seg)
        END IF
    END FOR
    RETURN parts
END FUNCTION

#+ Split on top-level commas, treating single-quoted runs (with '' escaping) as
#+ opaque so a comma inside a quoted key value is not a separator.
PRIVATE FUNCTION splitTopLevel(s STRING) RETURNS DYNAMIC ARRAY OF STRING
    DEFINE out DYNAMIC ARRAY OF STRING
    DEFINE buf base.StringBuffer
    DEFINE i, n INTEGER
    DEFINE c STRING
    DEFINE inStr BOOLEAN = FALSE
    LET buf = base.StringBuffer.create()
    LET n = s.getLength()
    LET i = 1
    WHILE i <= n
        LET c = s.getCharAt(i)
        IF inStr THEN
            CALL buf.append(c)
            IF c == "'" THEN
                IF i < n AND s.getCharAt(i + 1) == "'" THEN
                    CALL buf.append("'")
                    LET i = i + 1
                ELSE
                    LET inStr = FALSE
                END IF
            END IF
        ELSE
            CASE
                WHEN c == "'"
                    CALL buf.append(c)
                    LET inStr = TRUE
                WHEN c == ","
                    LET out[out.getLength() + 1] = buf.toString()
                    CALL buf.clear()
                OTHERWISE
                    CALL buf.append(c)
            END CASE
        END IF
        LET i = i + 1
    END WHILE
    LET out[out.getLength() + 1] = buf.toString()
    RETURN out
END FUNCTION

#+ Index (1-based) of the first occurrence of ch outside single quotes, else 0.
PRIVATE FUNCTION indexOfUnquoted(s STRING, ch STRING) RETURNS INTEGER
    DEFINE i, n INTEGER
    DEFINE c STRING
    DEFINE inStr BOOLEAN = FALSE
    LET n = s.getLength()
    FOR i = 1 TO n
        LET c = s.getCharAt(i)
        IF c == "'" THEN
            LET inStr = NOT inStr
        ELSE
            IF (NOT inStr) AND c == ch THEN
                RETURN i
            END IF
        END IF
    END FOR
    RETURN 0
END FUNCTION

#+ Strip the surrounding single quotes from a string key predicate and undo the
#+ OData escape for an embedded quote ('' -> '), so Customers('O''B') addresses the
#+ key O'B. The Location header of a create doubles the quote the same way.
PRIVATE FUNCTION unquoteKey(k STRING) RETURNS STRING
    IF k IS NULL OR k.getLength() < 2 THEN
        RETURN k
    END IF
    IF k.getCharAt(1) == "'" AND k.getCharAt(k.getLength()) == "'" THEN
        RETURN k.subString(2, k.getLength() - 1).replaceAll("''", "'")
    END IF
    RETURN k
END FUNCTION

#+ Build the next-page link, preserving the active query options. newSkip is
#+ the absolute $skip for the following page (current skip + rows returned).
PRIVATE FUNCTION buildNextLink(
    baseUrl STRING,
    entitySet STRING,
    newSkip INTEGER,
    pSelect STRING,
    pFilter STRING,
    pOrderby STRING,
    pCount STRING,
    pExpand STRING)
    RETURNS STRING
    DEFINE buf base.StringBuffer

    LET buf = base.StringBuffer.create()
    CALL buf.append(SFMT("%1/%2?$skip=%3", baseUrl, entitySet, newSkip))
    IF pFilter IS NOT NULL AND pFilter.getLength() > 0 THEN
        CALL buf.append(SFMT("&$filter=%1", urlEncode(pFilter)))
    END IF
    IF pSelect IS NOT NULL AND pSelect.getLength() > 0 THEN
        CALL buf.append(SFMT("&$select=%1", urlEncode(pSelect)))
    END IF
    IF pOrderby IS NOT NULL AND pOrderby.getLength() > 0 THEN
        CALL buf.append(SFMT("&$orderby=%1", urlEncode(pOrderby)))
    END IF
    IF pCount IS NOT NULL AND pCount.getLength() > 0 THEN
        CALL buf.append(SFMT("&$count=%1", urlEncode(pCount)))
    END IF
    IF pExpand IS NOT NULL AND pExpand.getLength() > 0 THEN
        CALL buf.append(SFMT("&$expand=%1", urlEncode(pExpand)))
    END IF
    RETURN buf.toString()
END FUNCTION

#+ Percent-encode a query-option value (unreserved chars pass through).
PRIVATE FUNCTION urlEncode(s STRING) RETURNS STRING
    DEFINE buf base.StringBuffer
    DEFINE i INTEGER
    DEFINE c STRING
    IF s IS NULL THEN
        RETURN s
    END IF
    LET buf = base.StringBuffer.create()
    FOR i = 1 TO s.getLength()
        LET c = s.getCharAt(i)
        CASE
            WHEN (c >= "A" AND c <= "Z") OR (c >= "a" AND c <= "z")
                OR (c >= "0" AND c <= "9")
                CALL buf.append(c)
            WHEN c == "-" OR c == "_" OR c == "." OR c == "~"
                CALL buf.append(c)
            WHEN c == " "  CALL buf.append("%20")
            WHEN c == "'"  CALL buf.append("%27")
            WHEN c == "("  CALL buf.append("%28")
            WHEN c == ")"  CALL buf.append("%29")
            WHEN c == ","  CALL buf.append("%2C")
            WHEN c == "/"  CALL buf.append("%2F")
            WHEN c == ":"  CALL buf.append("%3A")
            OTHERWISE
                CALL buf.append(c)
        END CASE
    END FOR
    RETURN buf.toString()
END FUNCTION
