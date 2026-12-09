################################################################################
# ODataWrite.4gl
#
# The OData write pipeline (insert / update / replace / delete) and the hooks
# that let customer BDL code take part in it. Customers register function
# REFERENCES at startup; the pipeline calls them inside the request's
# transaction, so a hook can validate, derive values, stamp audit columns, veto
# the change, or perform the operation itself.
#
# THE ONE CALLBACK CONTRACT. Every hook, whatever the entity, phase or
# operation, has ONE signature (ODataTypes.T_ODataWriteFunc) and returns ONE
# record (ODataTypes.T_ODataWriteResult), built with proceed / reject / handled
# below. There are three phases, run in this order for each write:
#
#   BEFORE   validate / default / derive / veto. Edit req.payload in place.
#   EXECUTE  the write itself. With no hook registered the framework's GENERIC
#            INSERT / UPDATE / DELETE (ODataSqlWriter) runs. A hook here
#            OVERRIDES it and does the work its own way, answering handled
#            (with the stored entity); or answers continue to let the generic
#            write run for that request. This is also how a function-backed
#            entity implements writes: it has no generic SQL.
#   AFTER    react to the change (still inside the transaction, before COMMIT).
#
#     IMPORT FGL com.fourjs.odatalib.ODataTypes
#     IMPORT FGL com.fourjs.odatalib.ODataWrite
#     ...
#     DEFINE ok BOOLEAN
#     LET ok = ODataWrite.register("Customers", ODataTypes.WRITE_PHASE_BEFORE,
#         NULL, FUNCTION MyModule.beforeWrite)
#     LET ok = ODataWrite.register("Customers", ODataTypes.WRITE_PHASE_EXECUTE,
#         ODataTypes.WRITE_OP_DELETE, FUNCTION MyModule.softDelete)
#
#     FUNCTION beforeWrite(req ODataTypes.T_ODataWriteContext)
#         RETURNS ODataTypes.T_ODataWriteResult
#         IF req.operation = ODataTypes.WRITE_OP_DELETE THEN
#             RETURN ODataWrite.reject(409, NULL, "Customer has open orders", NULL)
#         END IF
#         RETURN ODataWrite.proceed()
#     END FUNCTION
#
# IMPORTANT: function-reference type compatibility includes PARAMETER NAMES. A
# hook MUST name its parameter `req`, and its module should declare
# WHENEVER ANY ERROR RAISE so a fault reaches invoke() instead of being
# swallowed. A hook must not COMMIT, ROLLBACK or BEGIN WORK: the transaction
# belongs to the pipeline (execute() below).
#
# The pipeline never calls a hook directly: it calls invoke(), which finds the
# hook, traps faults, and returns a NORMALISED result, so every call site sees
# the same shape whoever wrote the callback. Design: specs/write-design.md.
################################################################################
PACKAGE com.fourjs.odatalib

IMPORT util
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataError
IMPORT FGL com.fourjs.odatalib.ODataConfig
IMPORT FGL com.fourjs.odatalib.ODataProvider
IMPORT FGL com.fourjs.odatalib.ODataPayload
IMPORT FGL com.fourjs.odatalib.ODataSqlWriter

# Registry key used for "every operation of this entity".
CONSTANT ANY_OPERATION = "*"

# "entity|phase|operation" -> customer hook reference
PRIVATE DEFINE m_hooks DICTIONARY OF ODataTypes.T_ODataWriteFunc

# ---------------------------------------------------------------------------
# Result builders: the only supported way to make a T_ODataWriteResult
# ---------------------------------------------------------------------------

#+ Let the write go ahead (with the payload as the hook left it).
PUBLIC FUNCTION proceed() RETURNS ODataTypes.T_ODataWriteResult
    DEFINE res ODataTypes.T_ODataWriteResult
    LET res.outcome = ODataTypes.WRITE_OUTCOME_CONTINUE
    RETURN res
END FUNCTION

#+ Veto the write and roll the transaction back. status is the HTTP status
#+ (4xx/5xx; NULL means 400), code the OData error code (NULL derives it from
#+ the status), message the text for the client, target the property at fault
#+ (optional).
PUBLIC FUNCTION reject(
    status INTEGER, code STRING, message STRING, target STRING)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE res ODataTypes.T_ODataWriteResult
    LET res.outcome = ODataTypes.WRITE_OUTCOME_REJECT
    LET res.status = status
    LET res.code = code
    LET res.message = message
    LET res.target = target
    RETURN res
END FUNCTION

#+ Report that the hook performed the write itself (EXECUTE phase): the generic
#+ SQL write is skipped and entity is the stored entity. entity is required for
#+ a create (it is the response body, and its key builds the Location); it may
#+ be NULL for an update or delete. In the BEFORE and AFTER phases this is
#+ treated as continue.
PUBLIC FUNCTION handled(entity util.JSONObject)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE res ODataTypes.T_ODataWriteResult
    LET res.outcome = ODataTypes.WRITE_OUTCOME_HANDLED
    LET res.entity = entity
    RETURN res
END FUNCTION

# ---------------------------------------------------------------------------
# Registration
# ---------------------------------------------------------------------------

#+ Register a hook for an entity set, phase (ODataTypes.WRITE_PHASE_BEFORE,
#+ _EXECUTE or _AFTER) and operation (ODataTypes.WRITE_OP_*). A NULL operation registers the entity's
#+ default hook, used for every operation that has no hook of its own. One hook
#+ runs per phase: the exact operation if registered, otherwise the default.
#+ Registering again for the same key replaces the hook.
#+ Returns FALSE, registering nothing, for an empty entity name or an unknown
#+ phase or operation, so a typo cannot produce a hook that never fires.
PUBLIC FUNCTION register(
    entityName STRING, phase STRING, operation STRING,
    fn ODataTypes.T_ODataWriteFunc) RETURNS BOOLEAN
    # Propagate faults to the caller's exception boundary. Lexical and
    # module-scoped: governs every line after it in this module. See the full
    # rationale on the same directive in ODataService.
    WHENEVER ANY ERROR RAISE

    IF entityName IS NULL OR entityName.getLength() == 0 THEN
        RETURN FALSE
    END IF
    IF NOT isPhase(phase) THEN
        RETURN FALSE
    END IF
    IF operation IS NOT NULL AND NOT isOperation(operation) THEN
        RETURN FALSE
    END IF
    IF fn IS NULL THEN
        RETURN FALSE
    END IF
    LET m_hooks[hookKey(entityName, phase, operation)] = fn
    RETURN TRUE
END FUNCTION

#+ Remove every registered hook (for tests and re-configuration).
PUBLIC FUNCTION clearHooks()
    CALL m_hooks.clear()
END FUNCTION

#+ TRUE when a hook would run for the entity set, phase and operation.
PUBLIC FUNCTION hasHook(
    entityName STRING, phase STRING, operation STRING) RETURNS BOOLEAN
    RETURN m_hooks.contains(hookKey(entityName, phase, operation))
        OR m_hooks.contains(hookKey(entityName, phase, NULL))
END FUNCTION

# ---------------------------------------------------------------------------
# Invocation
# ---------------------------------------------------------------------------

#+ Run the hook for req.entity / req.phase / req.operation, if one is
#+ registered, and return a normalised result:
#+   no hook, or outcome NULL / continue      -> continue
#+   reject                                   -> status 400..599 (default 400),
#+                                               code defaulted from the status,
#+                                               message defaulted
#+   handled, EXECUTE phase                   -> handled (entity required on a
#+                                               create)
#+   handled, BEFORE or AFTER phase           -> continue
#+ A hook that breaks the contract (bad outcome, bad status, no entity on a
#+ create) or raises a runtime fault comes back as a reject with status 500, so
#+ the pipeline rolls back and answers; nothing a hook does escapes as a fault.
PUBLIC FUNCTION invoke(
    req ODataTypes.T_ODataWriteContext) RETURNS ODataTypes.T_ODataWriteResult
    DEFINE fn ODataTypes.T_ODataWriteFunc
    DEFINE res ODataTypes.T_ODataWriteResult
    DEFINE errNo INTEGER

    IF m_hooks.contains(hookKey(req.entity, req.phase, req.operation)) THEN
        LET fn = m_hooks[hookKey(req.entity, req.phase, req.operation)]
    ELSE
        IF m_hooks.contains(hookKey(req.entity, req.phase, NULL)) THEN
            LET fn = m_hooks[hookKey(req.entity, req.phase, NULL)]
        ELSE
            RETURN proceed()
        END IF
    END IF

    # The hook runs inside this TRY so that a runtime fault in customer code
    # (or in the SQL it runs) comes back as a normal result instead of
    # unwinding the pipeline past its ROLLBACK.
    TRY
        LET res = fn(req)
    CATCH
        LET errNo = status
        RETURN hookFault(req,
            SFMT("the callback raised a runtime error (status %1)", errNo))
    END TRY
    RETURN normalise(req, res)
END FUNCTION

# ---------------------------------------------------------------------------
# The write pipeline
# ---------------------------------------------------------------------------

#+ Run one write through the whole pipeline and return its outcome. It never
#+ raises: a runtime fault anywhere inside comes back as a 500 outcome after the
#+ transaction has been rolled back.
#+
#+   1. the entity allows this operation on this kind of URL      -> 405 + Allow
#+   2. a function-backed entity has an EXECUTE hook              -> 501
#+   3. If-Match (only * is supported: no ETags are issued)       -> 412
#+   4. validate the body into the payload (ODataPayload)         -> 400 / 501
#+   5. BEGIN WORK
#+   6. update / replace / delete: read the current entity        -> 404
#+      If-None-Match: * and the entity exists                    -> 412
#+   7. BEFORE hook                                               -> reject: roll back
#+   8. EXECUTE: the hook if one is registered and answers handled,
#+      else the generic ODataSqlWriter write                     -> 409 / 400 / 500
#+   9. create: work out the new key and read the entity back
#+  10. AFTER hook                                                -> reject: roll back
#+  11. COMMIT WORK
#+ Any failure after step 5 rolls everything back, so a failed request leaves no
#+ trace (OData 4.01 Part 1, 9.2). The caller must have authorised the request
#+ and must not hold a transaction of its own.
PUBLIC FUNCTION execute(
    entity ODataTypes.T_ODataEntity, wr ODataTypes.T_ODataWriteRequest)
    RETURNS ODataTypes.T_ODataWriteOutcome
    DEFINE out ODataTypes.T_ODataWriteOutcome
    DEFINE errNo INTEGER
    TRY
        LET out = executeCore(entity, wr)
    CATCH
        LET errNo = status
        CALL rollbackQuietly()
        RETURN failure(500, "InternalError",
            SFMT("Unhandled error writing '%1' (status %2)", entity.name, errNo),
            NULL)
    END TRY
    RETURN out
END FUNCTION

#+ The methods an entity set (isKeyReq FALSE) or a single entity (TRUE) allows,
#+ as an Allow header value. Reads are always allowed.
PUBLIC FUNCTION allowFor(
    entity ODataTypes.T_ODataEntity, isKeyReq BOOLEAN) RETURNS STRING
    DEFINE allow STRING
    LET allow = "GET"
    IF isKeyReq THEN
        IF isOn(entity.updatable) THEN
            LET allow = allow || ", PATCH, PUT"
        END IF
        IF isOn(entity.deletable) THEN
            LET allow = allow || ", DELETE"
        END IF
    ELSE
        IF isOn(entity.insertable) THEN
            LET allow = allow || ", POST"
        END IF
    END IF
    RETURN allow
END FUNCTION

PRIVATE FUNCTION executeCore(
    entity ODataTypes.T_ODataEntity, wr ODataTypes.T_ODataWriteRequest)
    RETURNS ODataTypes.T_ODataWriteOutcome
    DEFINE out ODataTypes.T_ODataWriteOutcome
    DEFINE pr ODataTypes.T_ODataPayloadResult
    DEFINE hr ODataTypes.T_ODataWriteResult
    DEFINE sw ODataTypes.T_ODataSqlWriteResult
    DEFINE rr ODataTypes.T_ODataResult
    DEFINE ctx ODataTypes.T_ODataWriteContext
    DEFINE keys DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart
    DEFINE keyProps DYNAMIC ARRAY OF STRING
    DEFINE payload, existing, stored, handledEntity util.JSONObject
    DEFINE genKey, ifMatch, keyValue STRING
    DEFINE isCreate, isHandled BOOLEAN
    DEFINE i, errNo INTEGER

    LET isCreate = (wr.operation == ODataTypes.WRITE_OP_CREATE)

    # 1. is this write allowed on this kind of URL for this entity?
    LET out = checkMethod(entity, wr)
    IF NOT out.ok THEN
        RETURN out
    END IF

    # 2. a function-backed entity has no generic write: it needs a hook.
    IF entity.provider != "sql"
        AND NOT hasHook(entity.name, ODataTypes.WRITE_PHASE_EXECUTE, wr.operation) THEN
        RETURN failure(501, "NotImplemented",
            SFMT("Entity set '%1' is function-backed: register an EXECUTE callback to enable writes",
                entity.name), NULL)
    END IF

    # 3. preconditions. No ETags are issued, so only "*" can match.
    IF NOT isCreate AND wr.ifMatch IS NOT NULL THEN
        LET ifMatch = wr.ifMatch.trim()
        IF ifMatch IS NOT NULL AND ifMatch != "*" THEN
            RETURN failure(412, "PreconditionFailed",
                "This service does not issue ETags; the only supported If-Match value is *",
                NULL)
        END IF
    END IF

    # 4. the body becomes the payload.
    IF wr.operation == ODataTypes.WRITE_OP_DELETE THEN
        LET payload = util.JSONObject.create()
    ELSE
        LET pr = ODataPayload.validate(entity, wr.operation, wr.body)
        IF NOT pr.ok THEN
            RETURN failure(pr.status, pr.code, pr.message, pr.target)
        END IF
        LET payload = pr.payload
    END IF

    # 5. one transaction for the request.
    TRY
        BEGIN WORK
    CATCH
        LET errNo = status
        RETURN failure(500, "InternalError",
            SFMT("Could not start a transaction (status %1); writes need a database with transactions",
                errNo), NULL)
    END TRY

    LET keys = wr.keyParts

    # 6. the entity as it is now.
    IF NOT isCreate THEN
        LET rr = ODataProvider.fetchByKeys(entity, keys)
        IF NOT rr.ok THEN
            RETURN abort(failure(ODataError.httpStatusFor(rr.errorCode),
                rr.errorCode, rr.errorMessage, NULL))
        END IF
        LET existing = rr.rows.get(1)
        IF wr.ifNoneMatch IS NOT NULL AND wr.ifNoneMatch.trim() == "*" THEN
            RETURN abort(failure(412, "PreconditionFailed",
                "If-None-Match: * fails because the entity already exists", NULL))
        END IF
    END IF

    # 7. BEFORE hook.
    LET ctx = newContext(entity, wr, ODataTypes.WRITE_PHASE_BEFORE, keys, payload,
        existing, NULL)
    LET hr = invoke(ctx)
    IF hr.outcome == ODataTypes.WRITE_OUTCOME_REJECT THEN
        RETURN abort(rejection(hr))
    END IF

    # 8. EXECUTE: the hook if it handles the request, else the generic write.
    LET ctx.phase = ODataTypes.WRITE_PHASE_EXECUTE
    LET hr = invoke(ctx)
    CASE hr.outcome
        WHEN ODataTypes.WRITE_OUTCOME_REJECT
            RETURN abort(rejection(hr))
        WHEN ODataTypes.WRITE_OUTCOME_HANDLED
            LET isHandled = TRUE
            LET handledEntity = hr.entity
        OTHERWISE
            IF entity.provider != "sql" THEN
                RETURN abort(failure(501, "NotImplemented",
                    SFMT("The EXECUTE callback for '%1' declined, and a function-backed entity has no generic write",
                        entity.name), NULL))
            END IF
            CASE wr.operation
                WHEN ODataTypes.WRITE_OP_CREATE
                    LET sw = ODataSqlWriter.insertRow(entity, payload)
                WHEN ODataTypes.WRITE_OP_DELETE
                    LET sw = ODataSqlWriter.deleteRow(entity, keys)
                OTHERWISE
                    LET sw = ODataSqlWriter.updateRow(entity, keys, payload)
            END CASE
            IF NOT sw.ok THEN
                RETURN abort(failure(sw.status, sw.code, sw.message, sw.target))
            END IF
    END CASE

    # 9. the stored entity (and, on create, its key).
    IF isCreate THEN
        IF isHandled THEN
            IF NOT keysFromEntity(entity, handledEntity, keys) THEN
                RETURN abort(failure(500, "InternalError",
                    SFMT("The EXECUTE callback for '%1' must return the created entity including its key",
                        entity.name), NULL))
            END IF
            LET stored = handledEntity
        ELSE
            # the key: generated by the database, or taken from the payload
            LET genKey = ODataConfig.generatedKeyProperty(entity)
            LET keyProps = ODataConfig.keyProperties(entity)
            CALL keys.clear()
            FOR i = 1 TO keyProps.getLength()
                IF keyProps[i] == genKey THEN
                    LET keyValue = sw.generatedKey
                ELSE
                    LET keyValue = ODataPayload.jsonText(payload, keyProps[i])
                END IF
                IF keyValue IS NULL THEN
                    RETURN abort(failure(500, "InternalError",
                        SFMT("The key of the created '%1' could not be determined", entity.name),
                        keyProps[i]))
                END IF
                LET keys[i].name = keyProps[i]
                LET keys[i].value = keyValue
            END FOR
            LET rr = ODataProvider.fetchByKeys(entity, keys)
            IF NOT rr.ok THEN
                RETURN abort(failure(500, "InternalError",
                    SFMT("The created '%1' could not be read back", entity.name), NULL))
            END IF
            LET stored = rr.rows.get(1)
        END IF
    ELSE
        IF wr.operation != ODataTypes.WRITE_OP_DELETE THEN
            IF isHandled AND handledEntity IS NOT NULL THEN
                LET stored = handledEntity
            ELSE
                IF hasHook(entity.name, ODataTypes.WRITE_PHASE_AFTER, wr.operation) THEN
                    LET rr = ODataProvider.fetchByKeys(entity, keys)
                    IF NOT rr.ok THEN
                        RETURN abort(failure(500, "InternalError",
                            SFMT("The updated '%1' could not be read back", entity.name),
                            NULL))
                    END IF
                    LET stored = rr.rows.get(1)
                END IF
            END IF
        END IF
    END IF

    # 10. AFTER hook.
    IF hasHook(entity.name, ODataTypes.WRITE_PHASE_AFTER, wr.operation) THEN
        LET ctx.phase = ODataTypes.WRITE_PHASE_AFTER
        LET ctx.keys = keys
        LET ctx.stored = stored
        LET hr = invoke(ctx)
        IF hr.outcome == ODataTypes.WRITE_OUTCOME_REJECT THEN
            RETURN abort(rejection(hr))
        END IF
    END IF

    # 11. commit.
    TRY
        COMMIT WORK
    CATCH
        LET errNo = status
        CALL rollbackQuietly()
        RETURN failure(500, "InternalError",
            SFMT("The transaction could not be committed (status %1)", errNo), NULL)
    END TRY

    LET out.ok = TRUE
    IF isCreate THEN
        LET out.keys = keys
        LET out.entity = stored
    END IF
    RETURN out
END FUNCTION

# 405 unless the entity allows this operation on this kind of URL.
PRIVATE FUNCTION checkMethod(
    entity ODataTypes.T_ODataEntity, wr ODataTypes.T_ODataWriteRequest)
    RETURNS ODataTypes.T_ODataWriteOutcome
    DEFINE out ODataTypes.T_ODataWriteOutcome
    DEFINE allow STRING
    LET allow = allowFor(entity, wr.isKeyReq)

    CASE wr.operation
        WHEN ODataTypes.WRITE_OP_CREATE
            IF wr.isKeyReq THEN
                RETURN notAllowed(allow, "POST creates an entity in an entity set; it cannot address a single entity")
            END IF
            IF NOT isOn(entity.insertable) THEN
                RETURN notAllowed(allow,
                    SFMT("Entity set '%1' does not allow insert", entity.name))
            END IF
        WHEN ODataTypes.WRITE_OP_DELETE
            IF NOT wr.isKeyReq THEN
                RETURN notAllowed(allow, "DELETE must address a single entity, e.g. Set(key)")
            END IF
            IF NOT isOn(entity.deletable) THEN
                RETURN notAllowed(allow,
                    SFMT("Entity set '%1' does not allow delete", entity.name))
            END IF
        OTHERWISE
            IF NOT wr.isKeyReq THEN
                RETURN notAllowed(allow, "PATCH and PUT must address a single entity, e.g. Set(key)")
            END IF
            IF NOT isOn(entity.updatable) THEN
                RETURN notAllowed(allow,
                    SFMT("Entity set '%1' does not allow update", entity.name))
            END IF
    END CASE
    LET out.ok = TRUE
    RETURN out
END FUNCTION

PRIVATE FUNCTION notAllowed(allow STRING, message STRING)
    RETURNS ODataTypes.T_ODataWriteOutcome
    DEFINE out ODataTypes.T_ODataWriteOutcome
    LET out = failure(405, "MethodNotAllowed", message, NULL)
    LET out.allow = allow
    RETURN out
END FUNCTION

#+ A BOOLEAN config flag, where an absent flag (NULL) means FALSE.
PRIVATE FUNCTION isOn(flag BOOLEAN) RETURNS BOOLEAN
    IF flag IS NULL THEN
        RETURN FALSE
    END IF
    RETURN flag
END FUNCTION

PRIVATE FUNCTION newContext(
    entity ODataTypes.T_ODataEntity, wr ODataTypes.T_ODataWriteRequest,
    phase STRING, keys DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart,
    payload util.JSONObject, existing util.JSONObject, stored util.JSONObject)
    RETURNS ODataTypes.T_ODataWriteContext
    DEFINE ctx ODataTypes.T_ODataWriteContext
    LET ctx.entity = entity.name
    LET ctx.operation = wr.operation
    LET ctx.phase = phase
    LET ctx.keyText = wr.keyText
    LET ctx.keys = keys
    LET ctx.payload = payload
    LET ctx.current = existing
    LET ctx.stored = stored
    LET ctx.auth = wr.auth
    RETURN ctx
END FUNCTION

# The key of an entity a callback returned, read from its key properties.
# FALSE when one is missing.
PRIVATE FUNCTION keysFromEntity(
    entity ODataTypes.T_ODataEntity, obj util.JSONObject,
    keys DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart) RETURNS BOOLEAN
    DEFINE keyProps DYNAMIC ARRAY OF STRING
    DEFINE i INTEGER
    DEFINE txt STRING
    IF obj IS NULL THEN
        RETURN FALSE
    END IF
    LET keyProps = ODataConfig.keyProperties(entity)
    CALL keys.clear()
    FOR i = 1 TO keyProps.getLength()
        IF NOT obj.has(keyProps[i]) THEN
            RETURN FALSE
        END IF
        LET txt = ODataPayload.jsonText(obj, keyProps[i])
        IF txt IS NULL THEN
            RETURN FALSE
        END IF
        LET keys[i].name = keyProps[i]
        LET keys[i].value = txt
    END FOR
    RETURN keyProps.getLength() > 0
END FUNCTION

PRIVATE FUNCTION failure(
    httpStatus INTEGER, code STRING, message STRING, target STRING)
    RETURNS ODataTypes.T_ODataWriteOutcome
    DEFINE out ODataTypes.T_ODataWriteOutcome
    LET out.ok = FALSE
    LET out.status = httpStatus
    LET out.code = code
    LET out.message = message
    LET out.target = target
    RETURN out
END FUNCTION

# A normalised reject result as an outcome.
PRIVATE FUNCTION rejection(hr ODataTypes.T_ODataWriteResult)
    RETURNS ODataTypes.T_ODataWriteOutcome
    RETURN failure(hr.status, hr.code, hr.message, hr.target)
END FUNCTION

# Roll the transaction back and hand the failure on.
PRIVATE FUNCTION abort(out ODataTypes.T_ODataWriteOutcome)
    RETURNS ODataTypes.T_ODataWriteOutcome
    CALL rollbackQuietly()
    RETURN out
END FUNCTION

# ROLLBACK WORK that tolerates there being nothing to roll back.
PRIVATE FUNCTION rollbackQuietly()
    TRY
        ROLLBACK WORK
    CATCH
        # no transaction open (or the connection is gone): nothing to undo
    END TRY
END FUNCTION

# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

#+ Apply the contract to whatever the hook returned.
PRIVATE FUNCTION normalise(
    req ODataTypes.T_ODataWriteContext, res ODataTypes.T_ODataWriteResult)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE httpStatus INTEGER
    DEFINE code, message STRING

    IF res.outcome IS NULL THEN
        RETURN proceed()
    END IF

    CASE res.outcome
        WHEN ODataTypes.WRITE_OUTCOME_CONTINUE
            RETURN proceed()

        WHEN ODataTypes.WRITE_OUTCOME_HANDLED
            IF req.phase != ODataTypes.WRITE_PHASE_EXECUTE THEN
                RETURN proceed()
            END IF
            IF req.operation == ODataTypes.WRITE_OP_CREATE AND res.entity IS NULL THEN
                RETURN hookFault(req,
                    "a callback that handles a create must return the created entity")
            END IF
            RETURN handled(res.entity)

        WHEN ODataTypes.WRITE_OUTCOME_REJECT
            # An unset status is NULL when the hook used reject(), but 0 in a
            # record it filled in by hand: both mean "the default, 400".
            LET httpStatus = res.status
            IF httpStatus IS NULL OR httpStatus == 0 THEN
                LET httpStatus = 400
            END IF
            IF httpStatus < 400 OR httpStatus > 599 THEN
                RETURN hookFault(req,
                    SFMT("the callback rejected with invalid HTTP status %1", httpStatus))
            END IF
            LET code = res.code
            IF code IS NULL OR code.getLength() == 0 THEN
                LET code = ODataError.codeForStatus(httpStatus)
            END IF
            LET message = res.message
            IF message IS NULL OR message.getLength() == 0 THEN
                LET message = "The request was rejected"
            END IF
            RETURN reject(httpStatus, code, message, res.target)

        OTHERWISE
            RETURN hookFault(req,
                SFMT("the callback returned unknown outcome '%1'", res.outcome))
    END CASE
END FUNCTION

#+ A reject for a hook that broke the contract or faulted. The text names the
#+ entity and what happened, never database or driver text.
PRIVATE FUNCTION hookFault(
    req ODataTypes.T_ODataWriteContext, what STRING)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN reject(500, "InternalError",
        SFMT("The %1 callback for '%2' failed: %3", req.phase, req.entity, what),
        NULL)
END FUNCTION

# Registry key. A NULL operation is the entity's default hook.
PRIVATE FUNCTION hookKey(
    entityName STRING, phase STRING, operation STRING) RETURNS STRING
    DEFINE op STRING
    LET op = operation
    IF op IS NULL THEN
        LET op = ANY_OPERATION
    END IF
    RETURN SFMT("%1|%2|%3", entityName, phase, op)
END FUNCTION

PRIVATE FUNCTION isPhase(phase STRING) RETURNS BOOLEAN
    RETURN phase == ODataTypes.WRITE_PHASE_BEFORE
        OR phase == ODataTypes.WRITE_PHASE_EXECUTE
        OR phase == ODataTypes.WRITE_PHASE_AFTER
END FUNCTION

PRIVATE FUNCTION isOperation(operation STRING) RETURNS BOOLEAN
    RETURN operation == ODataTypes.WRITE_OP_CREATE
        OR operation == ODataTypes.WRITE_OP_UPDATE
        OR operation == ODataTypes.WRITE_OP_REPLACE
        OR operation == ODataTypes.WRITE_OP_DELETE
END FUNCTION
