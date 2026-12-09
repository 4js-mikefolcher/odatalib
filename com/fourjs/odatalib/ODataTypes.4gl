################################################################################
# ODataTypes.4gl
#
# Shared public TYPE definitions for the odatalib framework:
#   - the in-memory schema model loaded from a .odata config file
#   - the normalised query model produced by the $-option parser
#
# These types are deliberately kept free of behaviour so every other module
# can import them without creating dependency cycles.
################################################################################
PACKAGE com.fourjs.odatalib

IMPORT util

# ---------------------------------------------------------------------------
# Schema model (mirrors the .odata JSON config; json_name maps wire keys)
# ---------------------------------------------------------------------------

# A single exposed property of an entity type.
PUBLIC TYPE T_ODataProperty RECORD
    name STRING,                                   # OData property name (wire)
    column STRING,                                 # backing DB column (sql provider)
    edmType STRING ATTRIBUTES(json_name = "type"), # Edm.String, Edm.Int32, ...
    isKey BOOLEAN ATTRIBUTES(json_name = "key"),   # part of the entity key?
    readOnly BOOLEAN                               # writes: client value ignored (computed / generated)
END RECORD

# One join-key pair of a navigation property: a property on THIS entity (`from`)
# matched against a property on the target entity (`to`). A list of pairs allows
# composite-column joins (v1 materialises single-pair joins).
PUBLIC TYPE T_ODataJoinPair RECORD
    fromProp STRING ATTRIBUTES(json_name = "from"),
    toProp STRING ATTRIBUTES(json_name = "to")
END RECORD

# A navigation property: a declared relationship to another entity set, exposed
# to $expand and as a CSDL <NavigationProperty>.
PUBLIC TYPE T_ODataNavigation RECORD
    name STRING,                                   # $expand token + nested JSON key
    target STRING,                                 # target entity set name
    kind STRING,                                   # "one" (object) | "many" (array)
    on DYNAMIC ARRAY OF T_ODataJoinPair            # join key pair(s)
END RECORD

# A single entity set + its backing provider binding.
PUBLIC TYPE T_ODataEntity RECORD
    name STRING,                                   # entity set name, e.g. "Customers"
    entityType STRING,                             # entity type name, e.g. "Customer"
    provider STRING,                               # "sql" | "function"
    source STRING,                                 # table/view (sql) or function id
    keyName STRING ATTRIBUTES(json_name = "key"),  # property name of the single key
    pageSize INTEGER,                              # server page size (0 -> default)
    insertable BOOLEAN,                            # POST allowed? (default FALSE: read-only)
    updatable BOOLEAN,                             # PATCH / PUT allowed? (default FALSE)
    deletable BOOLEAN,                             # DELETE allowed? (default FALSE)
    properties DYNAMIC ARRAY OF T_ODataProperty,
    navigation DYNAMIC ARRAY OF T_ODataNavigation  # declared relationships (optional)
END RECORD

# The whole service schema as declared in one .odata file.
PUBLIC TYPE T_ODataSchema RECORD
    service STRING,                                # OData service name
    namespace STRING,                              # CSDL namespace
    expandMaxRows INTEGER,                          # cap on rows fetched per $expand (0 -> default)
    expandMaxDepth INTEGER,                         # cap on $expand nesting depth (0 -> default)
    identifierQuote STRING                          # SQL identifier quote char (e.g. "`" for MySQL/MariaDB, "\"" for ANSI); empty -> unquoted
        ATTRIBUTES(json_name = "identifierQuote"),
    entities DYNAMIC ARRAY OF T_ODataEntity
END RECORD

# One component of a key predicate parsed from the request URL. `name` is the
# key property named in the URL (e.g. OrderDetails(OrderID=10248,ProductID=11));
# it is empty for the unnamed single-key form (e.g. Customers('ALFKI')), which
# the provider resolves to the entity's sole key property. An entity's key
# properties are the properties flagged isKey (or the single keyName shorthand).
PUBLIC TYPE T_ODataKeyPart RECORD
    name STRING,
    value STRING
END RECORD

# ---------------------------------------------------------------------------
# Normalised query model (output of ODataQuery.parse)
# ---------------------------------------------------------------------------

# One comparison/function predicate inside $filter.
# conjunction is the logical operator linking this predicate to the NEXT one
# ("and" / "or"); empty on the final predicate.
PUBLIC TYPE T_ODataFilter RECORD
    property STRING,
    operator STRING,        # eq ne gt lt ge le contains startswith endswith in
    func STRING,            # portable value fn wrapping the column on the LHS:
                            # tolower|toupper|trim|length|round ("" = plain column)
    value STRING,           # the single literal (empty for the `in` operator)
    values DYNAMIC ARRAY OF STRING,  # the value list for the `in` operator
    isNull BOOLEAN,         # TRUE when the literal was the bare keyword null
    conjunction STRING      # and | or | "" (trailing)
END RECORD

# One $orderby term.
PUBLIC TYPE T_ODataOrderBy RECORD
    property STRING,
    descending BOOLEAN
END RECORD

# One node of the parsed $filter expression tree. Nodes live in a flat pool
# (T_ODataQuery.filterNodes) and reference their children by 1-based pool index,
# so the RECORD need not contain itself (BDL has no recursive types):
#   kind = "pred"        -> pred holds a comparison / string-function predicate
#   kind = "and" | "or"  -> left and right are child node indices
#   kind = "not"         -> left is the (single) child node index, right unused
# The tree carries operator precedence and parenthesised grouping that the flat
# `filters` list cannot represent.
PUBLIC TYPE T_ODataFilterNode RECORD
    kind STRING,
    pred T_ODataFilter,
    left INTEGER,
    right INTEGER
END RECORD

# One node of the parsed $expand forest. A nested $expand cannot be modelled by
# embedding a T_ODataQuery (which itself contains the expand list -> illegal
# self-reference in BDL), so the whole forest is flattened into a pool
# (T_ODataQuery.expandNodes) and children are referenced by 1-based pool index
# (childRoots) -- the same technique the $filter tree uses (filterNodes). Each
# node carries the nested query options that apply to its target entity:
#   selectList  -> nested $select  (empty => all target properties)
#   orderby     -> nested $orderby (ordered before per-parent slicing)
#   filterNodes/filterRoot -> nested $filter tree (target-relative; 0 => none)
#   top/skip/hasTop        -> nested $top/$skip, applied PER PARENT at stitch
#   wantCount              -> nested $count -> "<nav>@odata.count" annotation
#   childRoots             -> nested $expand items (indices into expandNodes)
PUBLIC TYPE T_ODataExpandNode RECORD
    path STRING,
    selectList DYNAMIC ARRAY OF STRING,
    orderby DYNAMIC ARRAY OF T_ODataOrderBy,
    filterNodes DYNAMIC ARRAY OF T_ODataFilterNode,
    filterRoot INTEGER,
    top INTEGER,
    skip INTEGER,
    hasTop BOOLEAN,
    wantCount BOOLEAN,
    childRoots DYNAMIC ARRAY OF INTEGER
END RECORD

# One aggregate measure inside an $apply aggregate(...) clause.
#   source = measure property name (empty for the $count row count)
#   method = sum | average | min | max | countdistinct | count
#   alias  = output JSON key (a validated [A-Za-z_][A-Za-z0-9_]* identifier,
#            since it is emitted into the SQL AS clause)
PUBLIC TYPE T_ODataAggregate RECORD
    source STRING,
    method STRING,
    alias STRING
END RECORD

# Parsed $apply pipeline (v1: an optional leading filter(...) — parsed into the
# query's filterNodes as the pre-aggregation WHERE — then one groupby/aggregate).
#   present    = a $apply was supplied (route to the aggregation provider path)
#   hasGroupBy = a groupby(...) transformation is present
#   dims       = groupby dimension property names (output as their property names)
#   aggs       = aggregate measures (may be empty for a bare groupby((dims)))
PUBLIC TYPE T_ODataApply RECORD
    present BOOLEAN,
    hasGroupBy BOOLEAN,
    dims DYNAMIC ARRAY OF STRING,
    aggs DYNAMIC ARRAY OF T_ODataAggregate
END RECORD

# The full parsed set of query options for a collection request.
PUBLIC TYPE T_ODataQuery RECORD
    selectList DYNAMIC ARRAY OF STRING,
    # Flat list of every predicate leaf, in parse order. Kept for function
    # providers (and the key-lookup path) that scan for a specific predicate;
    # it does NOT carry grouping/precedence — use filterNodes/filterRoot for that.
    filters DYNAMIC ARRAY OF T_ODataFilter,
    # The authoritative parsed $filter as an expression tree (pool + root index,
    # 0 when there is no $filter). Carries and/or precedence, parentheses, not.
    filterNodes DYNAMIC ARRAY OF T_ODataFilterNode,
    filterRoot INTEGER,
    orderby DYNAMIC ARRAY OF T_ODataOrderBy,
    # Parsed $expand as a flat node forest: expandNodes is the pool (all levels),
    # expandRoots holds the indices of the top-level expand items. 0/empty => none.
    expandNodes DYNAMIC ARRAY OF T_ODataExpandNode,
    expandRoots DYNAMIC ARRAY OF INTEGER,
    apply T_ODataApply,     # parsed $apply aggregation pipeline (apply.present)
    top INTEGER,
    skip INTEGER,
    hasTop BOOLEAN,
    maxRows INTEGER,        # > 0 -> fetch up to this many rows, bypassing server paging
                            # (used by $expand's batched related fetch)
    wantCount BOOLEAN,
    ok BOOLEAN,             # FALSE if a query option was malformed/unsupported
    errorCode STRING,       # OData error code when ok == FALSE
    errorMessage STRING
END RECORD

# ---------------------------------------------------------------------------
# Provider result (returned by every provider to the serializer layer)
# ---------------------------------------------------------------------------
PUBLIC TYPE T_ODataResult RECORD
    rows util.JSONArray,    # array of row objects keyed by OData property name
    count INTEGER,          # total matching rows (only set when $count=true)
    hasMore BOOLEAN,        # a further server page exists -> emit @odata.nextLink
    ok BOOLEAN,
    errorCode STRING,
    errorMessage STRING
END RECORD

# ---------------------------------------------------------------------------
# $batch (JSON batch, OData v4.01)
# ---------------------------------------------------------------------------

# The outcome of handling one request through the shared non-raising dispatch
# core. For a direct GET the wrapper maps an error status to SetRestError; for a
# batch sub-request the status + body are echoed inside the batch response.
# body is the success payload OR the {"error":{code,message}} envelope object.
PUBLIC TYPE T_ODataSubResponse RECORD
    status INTEGER,
    code STRING,
    message STRING,
    body util.JSONObject,
    target STRING,              # error: the property at fault (optional)
    allow STRING,               # 405: the Allow header value
    location STRING             # 201: the Location / OData-EntityId URL
END RECORD

# One sub-request of a JSON batch ("requests" array element). Extra members the
# spec allows (headers, body, atomicityGroup) are ignored by the deserialiser.
PUBLIC TYPE T_ODataBatchItem RECORD
    id STRING,
    method STRING,
    url STRING                  # service-root-relative, e.g. "Orders?$top=2"
END RECORD

# The JSON batch request envelope: { "requests": [ … ] }.
PUBLIC TYPE T_ODataBatchRequest RECORD
    requests DYNAMIC ARRAY OF T_ODataBatchItem
END RECORD

# ---------------------------------------------------------------------------
# Authorization hook
#
# Because the OData endpoints are generic (one operation serves every entity),
# access control is enforced at runtime per request rather than with a static
# per-operation WSScope. GAS authenticates the caller; the framework builds a
# principal from the request context and hands it, with the target entity and
# operation, to a customer-registered authorizer that returns allow/deny.
# ---------------------------------------------------------------------------

# What the caller is trying to do + who they are (as seen after GAS auth).
PUBLIC TYPE T_ODataAuthContext RECORD
    entity STRING,              # target entity set
    operation STRING,          # read | create | update | delete
    key STRING,                # entity key for single-entity requests, else NULL
    scope STRING,              # scopes string (from GAS Scope ctx or a header)
    user STRING,               # authenticated user id (from a configured header)
    token STRING,              # Authorization header value
    headers DICTIONARY OF STRING  # forwarded request headers / claims
END RECORD

# Authorizer verdict. status is the HTTP code to use when denied (401/403).
PUBLIC TYPE T_ODataAuthResult RECORD
    allowed BOOLEAN,
    status INTEGER,
    message STRING
END RECORD

# Customer authorizer signature. Parameter name MUST be `auth` (function-
# reference types are name-sensitive):
#     FUNCTION name(auth T_ODataAuthContext) RETURNS T_ODataAuthResult
PUBLIC TYPE T_ODataAuthFunc FUNCTION(
    auth T_ODataAuthContext) RETURNS T_ODataAuthResult

# ---------------------------------------------------------------------------
# Function-provider callback type.
#
# A customer-authored BDL function registered for a "function" entity. It
# receives the entity-set name and the parsed query, applies business logic +
# access control, and returns the matching rows in result.rows (with ok / error
# set). The framework then applies $top/$skip paging, $count and @odata.nextLink
# over the returned rows.
#
# IMPORTANT: function-reference type compatibility includes PARAMETER NAMES.
# A registered function MUST have this exact signature, parameter names included:
#     FUNCTION name(entity STRING, query T_ODataQuery) RETURNS T_ODataResult
# ---------------------------------------------------------------------------
PUBLIC TYPE T_ODataProviderFunc FUNCTION(
    entity STRING, query T_ODataQuery) RETURNS T_ODataResult

# ---------------------------------------------------------------------------
# Write callbacks (insert / update / delete)
#
# Every write hook (before or after, any operation, any entity) has the SAME
# function type and returns the SAME record, so a callback written for one hook
# can be registered at any other. Hooks are registered with ODataWrite.register
# and results are built with ODataWrite.proceed / reject / handled. The design
# is in specs/write-design.md section 7.
# ---------------------------------------------------------------------------

# Write operations (T_ODataWriteContext.operation). PATCH is "update", PUT is
# "replace", POST is "create".
PUBLIC CONSTANT WRITE_OP_CREATE = "create"
PUBLIC CONSTANT WRITE_OP_UPDATE = "update"
PUBLIC CONSTANT WRITE_OP_REPLACE = "replace"
PUBLIC CONSTANT WRITE_OP_DELETE = "delete"

# Hook phases (T_ODataWriteContext.phase), in the order they run:
#   BEFORE   ahead of the write: validate, default, derive, stamp, veto.
#   EXECUTE  the write itself. With no hook registered the framework's generic
#            INSERT / UPDATE / DELETE runs; a hook here OVERRIDES it (it
#            returns WRITE_OUTCOME_HANDLED), or answers WRITE_OUTCOME_CONTINUE
#            to fall back to the generic write for that request.
#   AFTER    the change is made, still inside the transaction, before COMMIT.
PUBLIC CONSTANT WRITE_PHASE_BEFORE = "before"
PUBLIC CONSTANT WRITE_PHASE_EXECUTE = "execute"
PUBLIC CONSTANT WRITE_PHASE_AFTER = "after"

# Hook outcomes (T_ODataWriteResult.outcome).
#   CONTINUE  carry on (EXECUTE: run the generic write).
#   HANDLED   EXECUTE only: the hook performed the write; use result.entity.
#             Treated as CONTINUE in the BEFORE and AFTER phases.
#   REJECT    veto: roll back and answer with the status / code / message.
PUBLIC CONSTANT WRITE_OUTCOME_CONTINUE = "continue"
PUBLIC CONSTANT WRITE_OUTCOME_HANDLED = "handled"
PUBLIC CONSTANT WRITE_OUTCOME_REJECT = "reject"

# What the framework tells the hook. Everything runs inside the request's
# transaction, on the same database connection.
PUBLIC TYPE T_ODataWriteContext RECORD
    entity STRING,              # entity set, e.g. "Customers"
    operation STRING,           # WRITE_OP_*
    phase STRING,               # WRITE_PHASE_*
    keyText STRING,             # key as written in the URL (NULL on create, before)
    keys DYNAMIC ARRAY OF T_ODataKeyPart,  # parsed key; on create/after, the new key
    payload util.JSONObject,    # validated request body; BEFORE: edit it in place
    current util.JSONObject,    # the stored entity before the change (NULL on create)
    stored util.JSONObject,     # AFTER: the stored entity (NULL on delete)
    auth T_ODataAuthContext     # the caller: user, scope, headers
END RECORD

# What the hook tells the framework: the one return type of every hook.
# Build it with ODataWrite.proceed / reject / handled. An unset outcome is
# treated as WRITE_OUTCOME_CONTINUE.
PUBLIC TYPE T_ODataWriteResult RECORD
    outcome STRING,             # WRITE_OUTCOME_* (default continue)
    status INTEGER,             # reject: HTTP status 400..599 (default 400)
    code STRING,                # reject: OData error code (default from status)
    message STRING,             # reject: text for the client
    target STRING,              # reject: the property at fault (optional)
    entity util.JSONObject      # handled (EXECUTE): the entity as stored (required on create)
END RECORD

# The one write-callback signature. Parameter name MUST be `req`
# (function-reference types are name-sensitive):
#     FUNCTION name(req ODataTypes.T_ODataWriteContext)
#         RETURNS ODataTypes.T_ODataWriteResult
PUBLIC TYPE T_ODataWriteFunc FUNCTION(
    req T_ODataWriteContext) RETURNS T_ODataWriteResult

# ---------------------------------------------------------------------------
# Write pipeline records (framework-internal; see ODataPayload, ODataSqlWriter
# and ODataWrite)
# ---------------------------------------------------------------------------

# One write request as the pipeline sees it, after the HTTP layer has resolved
# the entity set, parsed the key and read the headers.
PUBLIC TYPE T_ODataWriteRequest RECORD
    operation STRING,           # WRITE_OP_*
    isKeyReq BOOLEAN,           # the URL addressed one entity, Set(key)
    keyText STRING,             # the raw key text from the URL (diagnostics)
    keyParts DYNAMIC ARRAY OF T_ODataKeyPart,
    body util.JSONObject,       # the client's JSON body (create / update / replace)
    ifMatch STRING,             # If-Match request header (NULL if absent)
    ifNoneMatch STRING,         # If-None-Match request header (NULL if absent)
    auth T_ODataAuthContext     # the caller (already authorised by the HTTP layer)
END RECORD

# Outcome of validating a client body into a writable payload.
PUBLIC TYPE T_ODataPayloadResult RECORD
    ok BOOLEAN,
    status INTEGER,             # when NOT ok: 400 or 501
    code STRING,
    message STRING,
    target STRING,              # the property at fault
    payload util.JSONObject     # ok: property name -> canonical typed value
END RECORD

# Outcome of one generic SQL write (ODataSqlWriter).
PUBLIC TYPE T_ODataSqlWriteResult RECORD
    ok BOOLEAN,
    status INTEGER,             # when NOT ok: HTTP status mapped from the sqlcode
    code STRING,
    message STRING,
    target STRING,
    rowsAffected INTEGER,       # NULL when nothing was executed
    generatedKey STRING         # INSERT: sqlca.sqlerrd[2] (the SERIAL), else NULL
END RECORD

# Outcome of the whole write pipeline (ODataWrite.execute).
PUBLIC TYPE T_ODataWriteOutcome RECORD
    ok BOOLEAN,
    status INTEGER,             # when NOT ok
    code STRING,
    message STRING,
    target STRING,
    allow STRING,               # 405: the methods the entity does allow
    keys DYNAMIC ARRAY OF T_ODataKeyPart,  # create: the new entity's key
    entity util.JSONObject      # create: the stored entity (the 201 body)
END RECORD
