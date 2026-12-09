################################################################################
# NorthwindRules.4gl
#
# Example business rules for OData WRITES to Customers: a BEFORE callback, the
# single callback shape every write hook has (ODataTypes.T_ODataWriteFunc). It is
# registered in NorthwindService with
#
#     ODataWrite.register("Customers", ODataTypes.WRITE_PHASE_BEFORE, NULL,
#         FUNCTION NorthwindRules.customerRules)
#
# It runs INSIDE the request's transaction, on the same database connection, so
# it can read the database, edit the payload the framework is about to write,
# or veto the change (the framework then rolls everything back). The framework's
# generic INSERT / UPDATE / DELETE does the actual write; to do it differently
# (a soft delete, a stored procedure, another system) register an EXECUTE hook
# for the same entity (see the README).
################################################################################
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataWrite

#+ Rules for Customers.
#+   create / replace : Country is required; CustomerID is stored upper-case.
#+   delete           : a customer that still has orders cannot be deleted.
#+ Signature MUST match ODataTypes.T_ODataWriteFunc (parameter name `req`).
PUBLIC FUNCTION customerRules(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    DEFINE orderCount INTEGER
    DEFINE keyValue, newId STRING

    # Faults in a callback must reach the framework's boundary (which rolls the
    # transaction back and answers 500), not be swallowed here.
    WHENEVER ANY ERROR RAISE

    CASE req.operation
        WHEN ODataTypes.WRITE_OP_CREATE
            IF req.payload.get("Country") IS NULL THEN
                RETURN ODataWrite.reject(400, NULL, "Country is required", "Country")
            END IF
            LET newId = req.payload.get("CustomerID")
            CALL req.payload.put("CustomerID", newId.toUpperCase())

        WHEN ODataTypes.WRITE_OP_REPLACE
            # PUT writes the whole entity, so the required value must be present.
            IF req.payload.get("Country") IS NULL THEN
                RETURN ODataWrite.reject(400, NULL, "Country is required", "Country")
            END IF

        WHEN ODataTypes.WRITE_OP_DELETE
            LET keyValue = req.keys[1].value
            SELECT COUNT(*) INTO orderCount FROM orders WHERE orders.customer_id = keyValue
            IF orderCount > 0 THEN
                RETURN ODataWrite.reject(409, NULL,
                    SFMT("Customer %1 has %2 order(s) and cannot be deleted", keyValue, orderCount),
                    NULL)
            END IF
    END CASE

    RETURN ODataWrite.proceed()
END FUNCTION
