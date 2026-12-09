################################################################################
# ODataError.4gl
#
# Emits OData v4 compliant error responses. The OData error envelope is:
#
#     { "error": { "code": "<code>", "message": "<text>" } }
#
# We model that shape with a WSError record whose single member `error` is a
# sub-record, so com.WebServiceEngine.SetRestError() serialises exactly the
# nested object OData clients expect, while also setting the HTTP status code.
################################################################################
PACKAGE com.fourjs.odatalib

IMPORT com

# Module-level WSError record reused for every error response.
PUBLIC DEFINE odataErrorBody RECORD ATTRIBUTES(WSError = "error")
    error RECORD
        code STRING,
        message STRING
    END RECORD
END RECORD

# The same envelope with the optional OData "target" (the property at fault).
# A separate record, used only when a target exists, so that the common error
# body does not carry a null "target" member.
PUBLIC DEFINE odataErrorBodyTarget RECORD ATTRIBUTES(WSError = "error")
    error RECORD
        code STRING,
        message STRING,
        target STRING
    END RECORD
END RECORD

#+ Map a framework error code to the matching HTTP status.
PUBLIC FUNCTION httpStatusFor(code STRING) RETURNS INTEGER
    CASE code
        WHEN "BadRequest"     RETURN 400
        WHEN "Unauthorized"   RETURN 401
        WHEN "Forbidden"      RETURN 403
        WHEN "NotFound"       RETURN 404
        WHEN "MethodNotAllowed"      RETURN 405
        WHEN "Conflict"              RETURN 409
        WHEN "PreconditionFailed"    RETURN 412
        WHEN "UnsupportedMediaType"  RETURN 415
        WHEN "NotImplemented" RETURN 501
        OTHERWISE             RETURN 500
    END CASE
END FUNCTION

#+ Map an HTTP status to the framework error code that httpStatusFor maps back
#+ to it (the default code for a write callback that rejects with only a
#+ status). Statuses with no named code give "BadRequest" for other 4xx and
#+ "InternalError" for everything else.
PUBLIC FUNCTION codeForStatus(httpStatus INTEGER) RETURNS STRING
    CASE httpStatus
        WHEN 400 RETURN "BadRequest"
        WHEN 401 RETURN "Unauthorized"
        WHEN 403 RETURN "Forbidden"
        WHEN 404 RETURN "NotFound"
        WHEN 405 RETURN "MethodNotAllowed"
        WHEN 409 RETURN "Conflict"
        WHEN 412 RETURN "PreconditionFailed"
        WHEN 415 RETURN "UnsupportedMediaType"
        WHEN 501 RETURN "NotImplemented"
        OTHERWISE
            IF httpStatus >= 400 AND httpStatus < 500 THEN
                RETURN "BadRequest"
            END IF
            RETURN "InternalError"
    END CASE
END FUNCTION

#+ Raise an OData error with an explicit HTTP status. Execution continues after
#+ this call (SetRestError does not return) — callers must RETURN immediately.
PUBLIC FUNCTION raise(httpStatus INTEGER, code STRING, message STRING)
    LET odataErrorBody.error.code = code
    LET odataErrorBody.error.message = message
    CALL com.WebServiceEngine.SetRestError(httpStatus, odataErrorBody)
END FUNCTION

#+ Raise an OData error that also names the property at fault. A NULL target
#+ gives the plain envelope. Like raise(), callers must RETURN immediately.
PUBLIC FUNCTION raiseTarget(
    httpStatus INTEGER, code STRING, message STRING, target STRING)
    IF target IS NULL OR target.getLength() == 0 THEN
        CALL raise(httpStatus, code, message)
        RETURN
    END IF
    LET odataErrorBodyTarget.error.code = code
    LET odataErrorBodyTarget.error.message = message
    LET odataErrorBodyTarget.error.target = target
    CALL com.WebServiceEngine.SetRestError(httpStatus, odataErrorBodyTarget)
END FUNCTION

#+ Raise an OData error, deriving the HTTP status from the framework code.
PUBLIC FUNCTION raiseCode(code STRING, message STRING)
    CALL raise(httpStatusFor(code), code, message)
END FUNCTION
