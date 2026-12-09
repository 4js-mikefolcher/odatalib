################################################################################
# WriteTestHooks.4gl
#
# Hook callbacks used by the write-callback tests in odata_test.4gl. Each one
# has the single write-callback signature (ODataTypes.T_ODataWriteFunc) and
# exercises one outcome or one way of breaking the contract, so the tests can
# check how ODataWrite.invoke normalises it.
#
# WHENEVER ANY ERROR RAISE is declared (as the contract asks of a hook module)
# so a runtime fault in hookFault reaches ODataWrite.invoke instead of being
# swallowed.
################################################################################
IMPORT util
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataWrite

#+ Let everything through unchanged.
PUBLIC FUNCTION hookContinue(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    WHENEVER ANY ERROR RAISE

    RETURN ODataWrite.proceed()
END FUNCTION

#+ Edit the payload in place (a server-set value) and continue.
PUBLIC FUNCTION hookStamp(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    CALL req.payload.put("CreatedBy", req.auth.user)
    RETURN ODataWrite.proceed()
END FUNCTION

#+ Reject with every field defaulted.
PUBLIC FUNCTION hookRejectBare(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.reject(NULL, NULL, NULL, NULL)
END FUNCTION

#+ Reject with a status and a target, but no code.
PUBLIC FUNCTION hookRejectConflict(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.reject(409, NULL, "The customer has open orders", "Country")
END FUNCTION

#+ Reject with an explicit code.
PUBLIC FUNCTION hookRejectCoded(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.reject(422, "Unprocessable", "Cannot process", NULL)
END FUNCTION

#+ Contract violation: a reject whose status is not an error status.
PUBLIC FUNCTION hookRejectBadStatus(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.reject(200, "BadRequest", "not an error status", NULL)
END FUNCTION

#+ Return the record untouched (outcome NULL).
PUBLIC FUNCTION hookUnset(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE res ODataTypes.T_ODataWriteResult
    RETURN res
END FUNCTION

#+ Contract violation: an outcome that is not one of the three.
PUBLIC FUNCTION hookUnknownOutcome(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE res ODataTypes.T_ODataWriteResult
    LET res.outcome = "bogus"
    RETURN res
END FUNCTION

#+ Report the change as done, returning a stored entity.
PUBLIC FUNCTION hookHandled(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE o util.JSONObject
    LET o = util.JSONObject.create()
    CALL o.put("ID", 42)
    RETURN ODataWrite.handled(o)
END FUNCTION

#+ Report the change as done, returning no entity.
PUBLIC FUNCTION hookHandledNone(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.handled(NULL)
END FUNCTION

#+ Raise a runtime fault (divide by zero).
PUBLIC FUNCTION hookFault(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE zero, n INTEGER
    LET zero = 0
    LET n = 1 / zero
    RETURN ODataWrite.proceed()
END FUNCTION

#+ Reject, putting the context the hook received into the message, so a test
#+ can check that the framework passed it through intact.
PUBLIC FUNCTION hookEcho(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.reject(400, NULL,
        SFMT("%1|%2|%3|%4|%5", req.entity, req.phase, req.operation,
            req.keyText, req.keys.getLength()),
        NULL)
END FUNCTION

#+ Reject, naming itself, to show which hook was selected.
PUBLIC FUNCTION hookDefault(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.reject(400, NULL, "default hook", NULL)
END FUNCTION

#+ Reject, naming itself, to show which hook was selected.
PUBLIC FUNCTION hookDelete(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    RETURN ODataWrite.reject(400, NULL, "delete hook", NULL)
END FUNCTION
