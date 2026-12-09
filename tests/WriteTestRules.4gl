################################################################################
# WriteTestRules.4gl
#
# Business-rule callbacks for the write-pipeline tests in write_test.4gl. They
# run INSIDE the request's transaction on the same connection, as real hooks do,
# and exercise each phase: BEFORE (stamp / veto), EXECUTE (override the generic
# write, or decline), AFTER (veto after the write, which must roll it back).
#
# Every one has the single write-callback signature ODataTypes.T_ODataWriteFunc.
# WHENEVER ANY ERROR RAISE is declared, as the contract asks of a hook module.
################################################################################
IMPORT util
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataWrite

# What afterRecord last saw (read back with lastSeen()).
PRIVATE DEFINE m_seen STRING

#+ BEFORE: stamp a server-set value into the payload (a create / update / replace).
PUBLIC FUNCTION beforeStamp(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    WHENEVER ANY ERROR RAISE

    IF req.operation != ODataTypes.WRITE_OP_DELETE THEN
        CALL req.payload.put("Note", "stamped:" || req.operation)
    END IF
    RETURN ODataWrite.proceed()
END FUNCTION

#+ BEFORE: veto a create of Code "VETO", and any delete of an entity whose
#+ current Code is "KEEP" (the hook sees the entity as it is now).
PUBLIC FUNCTION beforeVeto(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    # BDL does not short-circuit AND: touching req.current when it is NULL (a
    # create) would fault, so test the operation in its own IF first.
    IF req.operation == ODataTypes.WRITE_OP_CREATE THEN
        IF req.payload.get("Code") == "VETO" THEN
            RETURN ODataWrite.reject(409, NULL, "That code is reserved", "Code")
        END IF
    END IF
    IF req.operation == ODataTypes.WRITE_OP_DELETE THEN
        IF req.current.get("Code") == "KEEP" THEN
            RETURN ODataWrite.reject(409, NULL, "This item may not be deleted", NULL)
        END IF
    END IF
    RETURN ODataWrite.proceed()
END FUNCTION

#+ AFTER: reject once the row is written, so the pipeline must roll it back.
PUBLIC FUNCTION afterVeto(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    IF req.stored IS NOT NULL THEN
        IF req.stored.get("Code") == "AFTERVETO" THEN
            RETURN ODataWrite.reject(422, "Unprocessable", "Rejected after the write", NULL)
        END IF
    END IF
    RETURN ODataWrite.proceed()
END FUNCTION

#+ AFTER: record what the hook saw, so a test can check the context.
PUBLIC FUNCTION afterRecord(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE seen STRING
    LET seen = SFMT("%1|%2|keys=%3", req.operation, req.phase, req.keys.getLength())
    IF req.stored IS NOT NULL THEN
        LET seen = seen || "|stored=" || req.stored.get("Code")
    ELSE
        LET seen = seen || "|stored=NULL"
    END IF
    IF req.current IS NOT NULL THEN
        LET seen = seen || "|current=" || req.current.get("Code")
    ELSE
        LET seen = seen || "|current=NULL"
    END IF
    LET m_seen = seen
    RETURN ODataWrite.proceed()
END FUNCTION

#+ EXECUTE (override): create the row our own way (a fixed Qty and a marker
#+ Note) and return the stored entity. Other operations: decline, so the
#+ generic write runs.
PUBLIC FUNCTION overrideCreate(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE code STRING
    DEFINE newId INTEGER
    DEFINE entity util.JSONObject

    IF req.operation != ODataTypes.WRITE_OP_CREATE THEN
        RETURN ODataWrite.proceed()
    END IF
    LET code = req.payload.get("Code")
    INSERT INTO odw_items (code, qty, note) VALUES (code, 777, 'override')
    LET newId = sqlca.sqlerrd[2]
    LET entity = util.JSONObject.create()
    CALL entity.put("ID", newId)
    CALL entity.put("Code", code)
    CALL entity.put("Qty", 777)
    CALL entity.put("Note", "override")
    RETURN ODataWrite.handled(entity)
END FUNCTION

#+ EXECUTE (override): a SOFT delete. The row stays, its Note says so.
PUBLIC FUNCTION overrideSoftDelete(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE keyId INTEGER
    LET keyId = req.keys[1].value
    UPDATE odw_items SET note = 'soft-deleted' WHERE id = keyId
    RETURN ODataWrite.handled(NULL)
END FUNCTION

#+ EXECUTE: always decline (generic write runs, as if no override existed).
PUBLIC FUNCTION overrideDecline(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.proceed()
END FUNCTION

#+ EXECUTE: reject from the override itself.
PUBLIC FUNCTION overrideReject(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.reject(503, NULL, "Backend unavailable", NULL)
END FUNCTION

#+ EXECUTE: the whole implementation of a FUNCTION-backed entity's create.
PUBLIC FUNCTION functionCreate(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE entity util.JSONObject
    LET entity = util.JSONObject.create()
    CALL entity.put("Id", 5)
    CALL entity.put("Name", req.payload.get("Name"))
    RETURN ODataWrite.handled(entity)
END FUNCTION

#+ BEFORE: write a row, then fault. The pipeline must roll the row back.
PUBLIC FUNCTION beforeWriteThenFault(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE zero, n INTEGER
    INSERT INTO odw_items (code, qty) VALUES ('FAULTED', 1)
    LET zero = 0
    LET n = 1 / zero
    RETURN ODataWrite.proceed()
END FUNCTION

#+ What afterRecord last saw.
PUBLIC FUNCTION lastSeen() RETURNS STRING
    RETURN m_seen
END FUNCTION
