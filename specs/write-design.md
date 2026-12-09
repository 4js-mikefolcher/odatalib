# Write operations (`POST` / `PATCH` / `PUT` / `DELETE`) — Technical Design

**Status:** Implemented on branch `feat/write-operations` (PR #5), 2026-12-09. The write
suite passes on SQLite (285 checks) and, live, on Informix, PostgreSQL, MariaDB and Oracle
(289 each, Genero 6.00.02); the GAS-level suite (58 checks, GAS 6.00.05) passes. Informix on
Genero 5 is the one combination not validated (§12, §13).
**Author:** Drafted with Mike Folcher.
**Scope target:** odatalib. Additive: existing read-only services and configs behave exactly as before.
**Builds on:** the non-raising dispatch core in [`ODataService`](../com/fourjs/odatalib/ODataService.4gl)
(see [`batch-design.md`](batch-design.md) §2), the typed-bind approach of
[`ODataSqlProvider`](../com/fourjs/odatalib/ODataSqlProvider.4gl), the authorizer in
[`ODataAuth`](../com/fourjs/odatalib/ODataAuth.4gl) (whose context already carries
`create | update | delete`), and the function-reference registry pattern of
[`ODataFunctionProvider`](../com/fourjs/odatalib/ODataFunctionProvider.4gl).

---

## 1. Summary

Add OData v4 **create, update and delete** for entity sets, with **function-reference
callbacks** so that customer BDL can validate, transform, veto or fully take over a write.

```
POST   /Customers                 {"Name":"Ann", ...}   -> 201 Created   (body = the new entity)
PATCH  /Customers('ALFKI')        {"Name":"Anna"}        -> 204 No Content
PUT    /Customers('ALFKI')        {"Name":"Anna", ...}   -> 204 No Content
DELETE /Customers('ALFKI')                               -> 204 No Content
```

- **Opt-in per entity.** An entity set is read-only unless its `.odata` entry says
  `"insertable"`, `"updatable"` and/or `"deletable"`. Nothing changes for an existing config.
- **SQL entities** get framework-generated, parameterised `INSERT` / `UPDATE` / `DELETE`
  (typed binds, the same `identifierQuote` handling as reads), run in one transaction.
- **Callbacks** run **inside that transaction** in three phases, `BEFORE`, `EXECUTE` and `AFTER`,
  and can `continue`, `reject` (with an OData error), or declare the write `handled`.
  `BEFORE` and `AFTER` wrap the framework's write with business rules. **`EXECUTE` is the write
  itself: the framework has a generic `INSERT` / `UPDATE` / `DELETE`, and an `EXECUTE` hook
  overrides it**, per entity and per operation, so a soft delete, a stored-procedure insert or a
  write to a service that is not a table is the customer's own code. A function-backed entity has
  no generic write, so its writes are `EXECUTE` hooks.
- Everything goes through one **non-raising core** (`dispatchWrite`, over the `ODataWrite.execute`
  pipeline), the way `dispatchGet` serves GET and `$batch`, so a later `$batch` change set can
  reuse it unchanged.

### In scope
`POST`, `PATCH`, `PUT`, `DELETE` on an entity set / single entity; payload validation against
the declared Edm types; read-only (computed / generated) properties; generated keys; before and
after callbacks; per-operation authorization; OData error mapping for constraint violations;
`Location` / `OData-EntityId` / `OData-Version` response headers; docs and tests on all five
supported engines.

### Out of scope (each returns a clear `501` / `405`, or is a follow-up — see §13)
`ETag` / `If-Match` concurrency, `$batch` change sets, deep insert / deep update,
`@odata.bind`, upsert, `Prefer: return=…`, media entities, actions, `$ref` and navigation-path
writes, bulk / delta updates.

---

## 2. What the platform allows (verified 2026-12-09)

Everything below was measured with a throw-away GAS REST service (compile, run under a private
`httpdispatch`, `curl`), not assumed. The Genero MCP skills were not reachable in this session, so
these results are the authority for the design.

| Question | Result |
|---|---|
| JSON request body into a function? | Yes: a `util.JSONObject` parameter receives it, with nested objects, arrays, `null` and `@odata.*` members preserved. |
| `POST`, `PUT`, `DELETE` verbs? | Work (`WSPost`, `WSPut`, `WSDelete`) on every dispatcher tried. |
| **`PATCH`?** | `WSPatch` compiles. **The dispatcher must pass it through: GAS 6.00.05 does (204); the 6.00.01 and 7.00.00 dispatchers answer `501` before the request reaches the DVM.** |
| Success status code | **Static per function**: `WSRetCode = "201"` / `"204"`. It cannot vary per request, so `Prefer: return=minimal` cannot switch POST to 204. |
| **`PATCH` response body?** | **Not allowed.** `fglcomp` rejects it: `-9129 WSPatch operation does not allow an output parameter body`. PATCH is therefore `204`. |
| Response headers from BDL? | **Yes.** `RETURNS (…, STRING ATTRIBUTES(WSHeader, WSName = "Location"), …)` sets real response headers (verified: `Location`, `ETag`, `OData-EntityId`, `Preference-Applied`). **The README statement that the engine exposes no response-header control is wrong** and is corrected by this work. |
| **Headers on an *error* response (`Allow` on `405`)?** | **Not possible.** `WSErrorHeader` variants and a header member on the `WSError` record all ended in a GWS "Proxy error" or no header; the only working path is `SetRestError(status, record)`, which carries a body and no custom headers. The `405` therefore has no `Allow` header, and the library puts the allowed methods in the message. |
| Request headers? | Via `ctx[...]`, **keyed with the sender's own case**: a client that sends `if-match` or `prefer` in lower case is invisible to `ctx["If-Match"]`. Header lookup must be case-insensitive (scan `ctx.getKeys()`). The existing `ctx["Content-Type"]` read in `batch()` has the same weakness. |
| `X-HTTP-Method-Override`? | **Unusable.** GAS mangles every header whose name starts with `X-HTTP-Method`: the value arrives under a one-letter key (`e`, `t`). No method-override fallback is offered. |
| Bad bodies | Handled by GWS **before** BDL runs, with an empty body (no OData envelope): invalid JSON → `400`; a JSON array → `400`; wrong `Content-Type` → `400 No matching Rest operation found`; a `POST` with no `Content-Length` → `411`, with `Content-Length: 0` → `400`. These cannot be turned into OData errors from the library; they are documented. |
| Request metadata in `ctx` | `RequestVERB`, `RequestOPERATION`, `RequestURL`, `BaseURL` are available. |

### Database behaviour (identical on Informix 15, PostgreSQL, MariaDB, Oracle Free and SQLite)
Measured with `base.SqlHandle` on all five:

- `sqlca.sqlerrd[2]` after an `INSERT` into a `SERIAL` column is the generated key.
- `sqlca.sqlerrd[3]` after `UPDATE` / `DELETE` is the number of rows affected; a missing row is
  `0` with **no error**. The pipeline records it (`T_ODataSqlWriteResult.rowsAffected`) but does
  not act on it: the row was read inside the same transaction a moment earlier, so a `0` can only
  mean a concurrent delete between that read and the write (an `UPDATE` that changes nothing on
  MariaDB also reports `0`, so `0` cannot simply become `404`). A request that loses that race
  still answers `204`; closing it properly needs the `ETag` / `If-Match` follow-up (§13).
- A unique violation is **`sqlcode -268`** and a NOT NULL violation **`-391`**, on every engine
  (the driver maps them). `SQLSTATE` is **not** portable (`23505` on PostgreSQL, `23000` on
  Informix/MariaDB, `HY000` on Oracle/SQLite), so integrity errors are classified by `sqlcode`.
  The one use of `SQLSTATE` is class `22` ("data exception": value too long, out of range), which
  is standard and is the only way to tell a client's oversize value from a server fault where the
  driver reports a generic `-6372` (PostgreSQL, MariaDB; Informix reports `22003` under `-1226` /
  `-1214`). Oracle's `SQLSTATE` is generic, so ORA-12899 and ORA-01438 are matched by number.
- Error text carries constraint and object names (`NORTHWIND.SYS_C0010089`); responses must
  **not** echo it.
- `BEGIN WORK` / `ROLLBACK WORK` work on all five (Informix: a logged database).

---

## 3. What the OData spec requires, and how this design meets it

From OData 4.01 Part 1 §11.4 (data modification), §8 (headers), §9 (errors). Section numbers in brackets.

| Requirement | Design |
|---|---|
| `POST` → `201` + representation of the created entity; **`Location` MUST** be returned [11.4.2, 8.3.3] | `201`; body = the entity read back by key (so it matches a later `GET` [11.4.1.5]); `Location` and `OData-EntityId` headers. |
| `return=minimal` / `return=representation` **MAY** be applied; unknown preferences **MUST** be ignored [8.2.8, 8.2.8.7] | Ignored. `POST` always `201` + body; `PATCH` / `PUT` / `DELETE` always `204`. Compliant, and forced by static status codes anyway. |
| Computed properties and key properties in the payload **MUST be ignored** [11.4.2, 11.4.3] | `"readOnly": true` properties and (on update) key properties are dropped from the payload, not rejected. |
| Unknown property on a non-open type: the service **MUST fail** [11.4.2, 11.4.3] | `400 BadRequest`, `target` = the property. |
| Omitted properties get default / `null` on create [11.4.2]; `PUT` replaces, missing updatable properties get defaults, a missing non-nullable property is `400` [11.4.3] | Create: omitted columns are left out of the `INSERT` (the database default applies). `PUT`: omitted updatable, non-key properties are set to `NULL`; a database NOT NULL violation (`-391`) is a `400`. |
| `PATCH` merges; properties not in the payload are not altered [11.4.3] | `UPDATE … SET` only the supplied properties. |
| `PATCH` / `PUT` to a missing entity: upsert **or fail** [11.4.4] | Fail with `404`. No upsert. |
| `DELETE` → `204`, empty body; missing entity → `404` [11.4.5, 9.2.1] | As written. |
| Any error: **no observable change** [9.2] | One transaction per request; rolled back on any failure, including a callback rejection. |
| Never create an entity in a partial state; a deep insert is all-or-nothing [11.4.2.1, 11.4.2.2] | Deep insert is not supported (`501`), so a request is either fully applied or not at all. |
| `405` **MUST** carry an `Allow` header [9.2.2] | A write to an entity set that does not allow it → `405`. **The engine cannot attach a header to an error response (measured, §2), so the `Allow` header is not sent**; the permitted methods are in the message instead (`Allowed methods: GET, POST`). This is a documented deviation. |
| Responses **MUST** include `OData-Version` [8.1.5] | Write responses return `OData-Version: 4.0` through a returned header. (GET responses still lack it; see §13.) |
| `If-Match` present → process **only if it matches** [8.2.4] | v1 issues no ETags, so only `If-Match: *` can be honoured. Any other value → `412 PreconditionFailed`. `If-None-Match: *` on an existing entity → `412`. See §13. |
| Error body: `code`, `message`, optional `target` [9.4] | The existing envelope plus an optional `target`. |
| Integrity violations: no code is prescribed [11.4] | `-268` unique, `-691` / `-692` foreign key → `409 Conflict`; `-391` NOT NULL, `-530` check → `400`; anything else `500`, without database text. |

---

## 4. HTTP surface

All four share the existing single-segment route, so the key stays inside the segment
(`Customers('ALFKI')`), exactly as for `GET`:

| Verb | Template | Function | Success |
|---|---|---|---|
| `POST` | `/{entitySet}` | `createEntity` | `201`, body, `Location`, `OData-EntityId`, `OData-Version` |
| `PATCH` | `/{entitySet}` | `patchEntity` | `204`, `OData-Version` |
| `PUT` | `/{entitySet}` | `replaceEntity` | `204`, `OData-Version` |
| `DELETE` | `/{entitySet}` | `deleteEntity` | `204`, `OData-Version` |

- `/$batch` and `/$metadata` are literal segments and still win over `/{entitySet}`.
- `POST` to a keyed segment, and `PATCH` / `PUT` / `DELETE` to a collection, are `405`.
- Each function takes the `X-OData-Scopes` / `X-OData-User` headers like the `GET` functions, and
  builds the authorization context the same way, with operation `create`, `update` or `delete`.
- **`PATCH` needs a dispatcher that passes it through (GAS 6.00.05 verified).** `PUT` works
  everywhere, but it replaces, so it is not a substitute.
- `Location` / `OData-EntityId` are the entity's canonical URL built from the key
  (`…/Customers('ALFKI')`, composite `…/OrderDetails(OrderID=1,ProductID=2)`), with string keys
  single-quoted and `'` doubled, then percent-encoded.

---

## 5. Configuration

Entity flags and one property flag. All absent by default, so an existing `.odata` file is read-only:

```json
{
  "name": "Customers", "entityType": "Customer", "provider": "sql",
  "source": "customers", "key": "CustomerID",
  "insertable": true, "updatable": true, "deletable": false,
  "properties": [
    { "name": "CustomerID",  "column": "customer_id",  "type": "Edm.Int32",  "key": true, "readOnly": true },
    { "name": "CompanyName", "column": "company_name", "type": "Edm.String" },
    { "name": "ModifiedDate","column": "modified_date","type": "Edm.DateTimeOffset", "readOnly": true }
  ]
}
```

- `updatable` governs both `PATCH` and `PUT`.
- `readOnly` means *computed by the server or database* (a serial key, an audit column).
  A client value is ignored (§3). **A before-callback may still set it**, so a callback can generate
  a key or stamp `ModifiedBy`; only clients are restricted.
- A `readOnly` single integer key marks the key as database-generated: after the `INSERT` the key
  is taken from `sqlca.sqlerrd[2]`. Composite or non-integer generated keys are produced by a
  callback.
- `function` entities have no SQL, so they are writable only when a callback takes the write (§7).

---

## 6. Request pipeline

Two layers, both non-raising, so a later `$batch` change set can reuse them unchanged:

- **`ODataService.dispatchWrite`** (HTTP): authorize, find the entity, read the headers, build a
  `T_ODataWriteRequest`, call the pipeline, and map its `T_ODataWriteOutcome` onto `SetRestError` or
  the success return values (`201` body + `Location` + `OData-EntityId`, or `204`), always with
  `OData-Version`. The four endpoints are thin wrappers around it.
- **`ODataWrite.execute(entity, wr)`** (the pipeline, no HTTP): everything from the method check
  to `COMMIT WORK`. It never raises; a fault comes back as a `500` after a rollback.

```
 HTTP  1. authorize(entity, create|update|delete, key)   -> 401 / 403   (before the lookup)
       2. find the entity                                 -> 404
 PIPE  3. entity allows this operation on this URL?       -> 405 (allowed methods in the message)
       4. function-backed and no EXECUTE hook?            -> 501
       5. If-Match (only * is honoured)                   -> 412
       6. validate the body into the payload              -> 400 / 501   (ODataPayload)
       7. BEGIN WORK
       8. update / replace / delete: read the stored entity -> 404 if absent
          If-None-Match: * and it exists                  -> 412
       9. BEFORE hook                                      -> reject: roll back
      10. EXECUTE: the hook if one is registered and answers handled,
          otherwise the generic SQL write                  -> 409 / 400 / 500   (ODataSqlWriter)
      11. create: the new key (database-generated, from the payload, or from the entity the
          EXECUTE hook returned), then read the entity back by key
      12. AFTER hook                                       -> reject: roll back everything
      13. COMMIT WORK
          any failure after step 7: ROLLBACK WORK, then the error
 HTTP 14. build the response
```

A runtime fault anywhere in 3-13 is caught at the pipeline boundary, rolled back, and returned as a
`500` (same net as `dispatchGet`: it traps conversion and divide-by-zero errors, not array-bound
violations). The text names the entity and the runtime status number, never database or driver text.

The stored entity is read back for `create` always (the `201` body must match a later `GET`), and
for `update` / `replace` only when an `AFTER` hook is registered, so a plain `PATCH` costs two
statements (the existence read and the `UPDATE`).

`BEGIN WORK` assumes the service connection has no open transaction. Unlogged Informix databases
are not supported for writes (the README already lists them as not covered).

---

## 7. Callbacks: one contract

Every write hook, before or after, for any operation and any entity, has the **same function type and
returns the same record**. Both are public and live in `ODataTypes`; there is no other callback shape
for writes, so a callback written for one hook can be registered at any other.

```4gl
# What the framework tells the hook.
PUBLIC TYPE T_ODataWriteContext RECORD
    entity    STRING,                  # entity set, e.g. "Customers"
    operation STRING,                  # WRITE_OP_CREATE | WRITE_OP_UPDATE | WRITE_OP_REPLACE | WRITE_OP_DELETE
    phase     STRING,                  # WRITE_PHASE_BEFORE | WRITE_PHASE_EXECUTE | WRITE_PHASE_AFTER
    keyText   STRING,                  # key as written in the URL (NULL on create)
    keys      DYNAMIC ARRAY OF T_ODataKeyPart,   # parsed key; on create/after, the new key
    payload   util.JSONObject,         # validated request body. BEFORE: edit it in place.
                                       # EXECUTE: what the hook should write.
    current   util.JSONObject,         # stored entity before the change (NULL on create)
    stored    util.JSONObject,         # AFTER: the stored entity (NULL for delete)
    auth      T_ODataAuthContext       # principal: user, scope, headers
END RECORD

# What the hook tells the framework. The one return type of every hook.
PUBLIC TYPE T_ODataWriteResult RECORD
    outcome   STRING,                  # WRITE_OUTCOME_CONTINUE (default) | WRITE_OUTCOME_HANDLED | WRITE_OUTCOME_REJECT
    status    INTEGER,                 # reject: HTTP status, 400..599 (default 400)
    code      STRING,                  # reject: OData error code (default from status)
    message   STRING,                  # reject: text for the client
    target    STRING,                  # reject: the property at fault (optional)
    entity    util.JSONObject          # handled: the entity as stored (required on create;
                                       # optional on update, used as the AFTER hook's stored)
END RECORD

# The one callback signature. The parameter name MUST be `req` (function-reference
# types are name-sensitive).
PUBLIC TYPE T_ODataWriteFunc FUNCTION(req T_ODataWriteContext) RETURNS T_ODataWriteResult
```

The three string vocabularies are public constants in `ODataTypes`, so callers never type a bare
literal: `WRITE_OP_CREATE`, `WRITE_OP_UPDATE`, `WRITE_OP_REPLACE`, `WRITE_OP_DELETE`; `WRITE_PHASE_BEFORE`,
`WRITE_PHASE_EXECUTE`, `WRITE_PHASE_AFTER`; `WRITE_OUTCOME_CONTINUE`, `WRITE_OUTCOME_HANDLED`, `WRITE_OUTCOME_REJECT`.

### Registration and the result builders (module `ODataWrite`)

```4gl
# operation NULL = every operation of that entity that has no hook of its own
LET ok = ODataWrite.register("Customers", ODataTypes.WRITE_PHASE_BEFORE, NULL,
    FUNCTION CustomerRules.beforeWrite)
LET ok = ODataWrite.register("Customers", ODataTypes.WRITE_PHASE_BEFORE,
    ODataTypes.WRITE_OP_DELETE, FUNCTION CustomerRules.beforeDelete)   # overrides the NULL one

ODataWrite.proceed()                              # RETURNS T_ODataWriteResult: continue
ODataWrite.reject(status, code, message, target)  # RETURNS T_ODataWriteResult: reject
ODataWrite.handled(entity)                        # RETURNS T_ODataWriteResult: handled
```

- A hook is found by **(entity, phase, operation)**; if there is none for the exact operation, the
  entity's `NULL`-operation hook is used. Exactly one hook runs per phase, so the author chooses:
  one function that switches on `req.operation`, or one function per operation, with the same type.
  (`PATCH` is operation `update` and `PUT` is `replace`; an `EXECUTE` hook for `update` does not
  catch a `PUT`, so a customer who overrides both registers both, or registers the `NULL` default.)
- `register` returns `FALSE` (and registers nothing) for an unknown phase or operation, so a typo
  cannot produce a hook that silently never fires.
- The builders are the only supported way to make a result, so every hook answers in the same
  shape. A hook that returns the bare record with `outcome` NULL is treated as `continue`.

### One place that interprets results (`ODataWrite.invoke`)

The pipeline never calls a hook directly. `invoke(req)` finds the hook, calls it inside a
`TRY`/`CATCH`, and returns a **normalised** `T_ODataWriteResult`, so every call site sees the same
thing whoever wrote the callback:

| Hook returns | `invoke` gives the pipeline |
|---|---|
| no hook registered | `continue` |
| `outcome` NULL | `continue` |
| `reject`, `status` NULL | `reject`, 400 |
| `reject`, `code` NULL | `reject`, code derived from the status (`ODataError.codeForStatus`) |
| `reject`, `status` outside 400..599 | `reject`, 500 `InternalError`: the hook is at fault |
| `handled` in the **after** phase | `continue` |
| `handled`, operation `create`, `entity` NULL | `reject`, 500: a created entity must be returned |
| any other `outcome` text | `reject`, 500 |
| runtime fault inside the hook | `reject`, 500 `InternalError`; the text names the entity and the runtime status number, never database or driver text |

### Meaning of the outcomes

| Outcome | `BEFORE` | `EXECUTE` | `AFTER` |
|---|---|---|---|
| `continue` | Go on to the write, using `req.payload` **as the hook left it**. | **Decline:** the generic SQL write runs for this request. (A function-backed entity has none, so it is `501`.) | Proceed to commit. |
| `reject` | Roll back; respond with `status` / `code` / `message` / `target`. | Same. | Roll back everything, including the write. |
| `handled` | Treated as `continue` (a hook that is not the writer cannot take the write). | **The hook did the write itself.** The framework skips its SQL and uses `entity` as the result. | Treated as `continue`. |

An `EXECUTE` hook can therefore **override per request**: it inspects `req.current` / `req.payload`
and either does the work (`handled`) or returns `continue` for the cases the generic write already
handles well.

Rules:

- Hooks run **inside the request's transaction**, on the same connection. They may run SQL.
  They must not `COMMIT`, `ROLLBACK` or `BEGIN WORK`.
- `payload` and `current` are live `util.JSONObject`s: editing `payload` in the before phase is
  how a hook applies defaults, derives values or stamps audit columns.
- A **function-backed** entity (`"provider": "function"`) has no generic write: its `EXECUTE`
  hook *is* the implementation. With none registered, a write is `501`, before any transaction.
- An `EXECUTE` hook that answers `handled` for a **create** must return the entity as stored,
  including its key: that is the `201` body and the source of `Location`. For an update or delete
  it may return `NULL`; an update's `entity`, when given, is what the `AFTER` hook sees as `stored`.
- The hook's module should declare `WHENEVER ANY ERROR RAISE`, as documented for read callbacks, so
  a fault reaches `invoke` instead of being swallowed.
- The existing read-side signatures (`T_ODataAuthFunc`, `T_ODataProviderFunc`) are not changed.

Example, one function for the entity:

```4gl
FUNCTION beforeWrite(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    CASE req.operation
        WHEN ODataTypes.WRITE_OP_CREATE
            IF req.payload.get("Country") IS NULL THEN
                RETURN ODataWrite.reject(400, NULL, "Country is required", "Country")
            END IF
            CALL req.payload.put("CreatedBy", req.auth.user)      # server-set value
        WHEN ODataTypes.WRITE_OP_DELETE
            IF hasOpenOrders(req.current.get("CustomerID")) THEN
                RETURN ODataWrite.reject(409, NULL, "The customer has open orders", NULL)
            END IF
    END CASE
    RETURN ODataWrite.proceed()
END FUNCTION
```

Example, overriding the delete with a soft delete (an `EXECUTE` hook; the entity is never removed):

```4gl
LET ok = ODataWrite.register("Customers", ODataTypes.WRITE_PHASE_EXECUTE,
    ODataTypes.WRITE_OP_DELETE, FUNCTION CustomerRules.softDelete)

FUNCTION softDelete(req ODataTypes.T_ODataWriteContext)
    RETURNS ODataTypes.T_ODataWriteResult
    UPDATE customers SET active = 0 WHERE customer_id = req.current.get("CustomerID")
    RETURN ODataWrite.handled(NULL)
END FUNCTION
```

---

## 8. Payload validation (`ODataPayload`) and SQL layer (`ODataSqlWriter`)

The two halves are separate modules. `ODataPayload.validate(entity, operation, body)` turns the
request body into the payload and owns every `400` / `501` that does not need the database;
`ODataSqlWriter` turns a payload into SQL and owns the `409` / `400` / `500` that do.

**Payload (`ODataPayload`):** annotations (`@odata.*`) are ignored; `@odata.bind` and a navigation
property in the body are `501`; an unknown property is `400` with `target`; `readOnly` properties
and, on update, key properties are ignored; each value is checked against its Edm type (`400`);
`Binary`, `Duration`, `TimeOfDay`, collections and complex values are `501`. `Int64` and `Decimal`
stay as strings so they stay exact **when sent as JSON strings** (a JSON number is rounded to binary64
by the parser before the library sees it); `DateTimeOffset` is accepted in UTC only (a non-zero
offset is `400`) and canonicalised to `…Z`, and the space form a read emits (`yyyy-mm-dd hh:mm:ss`) is
accepted as UTC so a `GET` result can be sent back with `PUT`; `Date` also tolerates a midnight time
(Oracle returns a `DATE` as a date-time). An empty string `""` is bound as an empty string, not as
`NULL`. A read-then-write round trip is exact for every type except `""` (a read shows `null`) and an
`Int64` / `Decimal` wider than about 15 digits: the read serialiser emits those as JSON numbers, so the
client already holds a rounded double, and sending it back changes the stored value silently (or is a `400`
once the rounding leaves the range). Fixing that is a read-path change (emit such values as strings, OData's
`IEEE754Compatible` form), kept on the roadmap with the `Date` / `DateTimeOffset` / `Boolean` serialisation. `PUT` nulls every omitted writable non-key property. A create
requires every key property that is neither `readOnly` nor the generated key.

**SQL (`ODataSqlWriter`):**

- `INSERT INTO t (cols) VALUES (?, …)`, `UPDATE t SET c = ?, … WHERE key = ?`,
  `DELETE FROM t WHERE key = ?`, through `base.SqlHandle`, identifiers through the same `qid()`
  quoting as reads. Values are always bound, never concatenated.
- Keys are never in the `SET` list. An `UPDATE` with nothing to set is a no-op (`PATCH {}` → `204`
  after the existence check); an `INSERT` of an empty payload is `400`.
- Edm type → accepted JSON → bound BDL type:

| Edm | JSON accepted | Bound as |
|---|---|---|
| `String`, `Guid` | string | `STRING` |
| `Boolean` | `true` / `false` | `BOOLEAN` |
| `Byte`, `SByte`, `Int16`, `Int32` | integral number | `INTEGER` |
| `Int64` | integral number or string | `BIGINT` |
| `Single`, `Double` | number | `FLOAT` |
| `Decimal` | number or string | `DECIMAL` (up to 16 significant digits), `DECIMAL(32)` for more; MariaDB refuses the wide bind (§12) |
| `Date` | `YYYY-MM-DD` | `DATE` |
| `DateTimeOffset` | ISO 8601, UTC | `DATETIME YEAR TO FRACTION(5)` (see risk R1) |
| `Binary`, `Duration`, `TimeOfDay`, collections, complex | | `501` |

  `null` is accepted for any property; the database decides whether it is allowed.
- Errors → HTTP by `sqlcode`: `-268`, `-239` (unique), `-691`, `-692` (foreign key) → `409 Conflict`;
  `-391` (NOT NULL), `-530` (check) → `400`; anything else → `500 InternalError` with
  `Database error (SQLCODE n)`, never the driver text. Measured on every engine (§12): the MariaDB
  driver reports a `CHECK` violation and an omitted NOT NULL column as the generic `-6372` with the
  server's own number in `sqlca.sqlerrd[2]`, and `classifyDriverError` maps `1048`, `1364`, `4025`
  and `3819` to `400`. A value that does not fit its column (`SQLSTATE` class `22`, or ORA-12899 /
  ORA-01438) is `400` too, with a fixed message.

---

## 9. Authorization

No change to the contract: `T_ODataAuthContext.operation` already allows `create | update | delete`,
so the built-in scope authorizer wants `Customers.create`, `Customers.update`, `Customers.delete`,
and `NorthwindAuth`-style custom authorizers work as written. `PATCH` and `PUT` are both `update`.
The check runs first, before the entity is looked up, so a denial does not reveal what exists.
A callback also receives `auth`, so row-level rules ("only your own customers") belong there.

---

## 10. Errors

Existing envelope, plus an optional `target`:

```json
{ "error": { "code": "BadRequest", "message": "Unknown property 'Nme'", "target": "Nme" } }
```

New codes in `ODataError.httpStatusFor`: `Conflict` 409, `MethodNotAllowed` 405,
`PreconditionFailed` 412, `UnsupportedMediaType` 415. Database messages are never echoed (§2).

---

## 11. Implementation map

| File | Change |
|---|---|
| `ODataTypes` | `insertable` / `updatable` / `deletable` on the entity, `readOnly` on the property; `T_ODataWriteContext`, `T_ODataWriteResult`, `T_ODataWriteFunc`, `T_ODataWriteRequest`, `T_ODataPayloadResult`, `T_ODataSqlWriteResult`, `T_ODataWriteOutcome`, and the `WRITE_OP_*`, `WRITE_PHASE_*`, `WRITE_OUTCOME_*` constants. |
| `ODataWrite` (new) | Hook registry, `proceed` / `reject` / `handled`, `invoke` (§7), `allowFor`, and `execute`, the transaction pipeline of §6. |
| `ODataPayload` (new) | Body → payload: annotations, unknown / read-only / key properties, Edm type checks, canonical forms (§8). |
| `ODataSqlWriter` (new) | Generic insert / update / delete, typed binds, `sqlcode` classification, generated key. |
| `ODataService` | The four endpoints, `dispatchWrite`, a case-insensitive request-header lookup, the key-URL builder, response-header returns. `batch()` keeps returning `405` for write sub-requests. |
| `ODataError` | `405` / `409` / `412` / `415`, `codeForStatus`, and `raiseTarget` (error `target`). |
| `ODataConfig` | `isReadOnly` (NULL-safe) and `generatedKeyProperty`. |
| `ODataSqlProvider` | `qid`, `isIntLiteral`, `isDecimalLiteral`, `isIsoDate`, `isoToDate` made `PUBLIC` for the writer. No behaviour change. |
| `ODataFunctionProvider` | Nothing; function entities write only through an `EXECUTE` hook (§7). |
| `README.md` | Write section, config reference, the callback guide, the GAS 6.00.05 note for `PATCH`, the `405` limitation; **corrects the response-header statement**. |
| `examples/` | `NorthwindRules` (a `BEFORE` hook on Customers), a writable Customers entity, a primary key on the sample table. |
| `tests/` | `write_test` (in-process), `WriteTestHooks` / `WriteTestRules` (hook fixtures), `write.odata`, `gas_write_test.sh` (GAS level), plus contract tests in `odata_test`. |

**Conventions.** New code follows the library's own style, not the personal Genero standards
where they differ (confirmed by the author): `T_OData…` type names, `UPPER_SNAKE` constants,
`m_` module variables, `DEFINE` locals at the top of the function, 4-space indent, `#+` doc
comments, `WHENEVER ANY ERROR RAISE` in the first public function of a module, and no `RETURNS ()`
on a function that returns nothing. Keywords, case rules and `-Wall` (no `-8440` warnings) still apply.

---

## 12. Test plan

Status: (1) 285 checks in `tests/write_test.4gl` plus the contract tests in `odata_test.4gl`, all
passing; (2) done, see below; (3) 58 checks in `tests/gas_write_test.sh` against GAS 6.00.05, all
passing.

1. **In-process (SQLite in memory, part of `make test`):** each verb through `ODataWrite.execute`;
   every validation path (unknown property, wrong type, read-only ignored, key in the body,
   nested object / `@odata.bind` → `501`); `PATCH` vs `PUT` semantics; generated keys; composite
   keys; `404`s; `If-Match: *`; each callback outcome in each phase; rollback when an after-callback
   rejects; a callback fault; authorization per operation; a function-backed entity with and without
   an `EXECUTE` hook; an `EXECUTE` override that handles, declines, rejects and faults; `409` / `400`
   mapping.
2. **All five engines (live):** `write_test` with `ODATA_WRITE_DB` set creates and drops its own
   scratch tables (`odw_*`, never the sample data) and runs the same checks on Informix,
   PostgreSQL, MariaDB and Oracle, including the `DATETIME` bind, the generated key, and
   unique / foreign-key / `CHECK` / NOT NULL violations. Results (2026-12-09, passed / failed):

   | Genero | Informix | PostgreSQL | MariaDB | Oracle | SQLite |
   |---|---|---|---|---|---|
   | 6.00.02 | 289/0 | 289/0 | 289/0 | 289/0 | 285/0 |
   | 5.01.07 | not valid (below) | 289/0 | 289/0 | 289/0 | n/a |
   | 5.01.01 | not valid (below) | 289/0 | 289/0 | no connection | n/a |

   Findings: the MariaDB driver cannot bind a `DECIMAL(P>16)`, so decimals bind as 16 digits
   unless more are needed; it reports `CHECK` and omitted-NOT-NULL errors as `-6372` with the
   native number in `sqlerrd[2]`, which the writer now reads; Oracle returns a `DATE` as a
   date-time (a read-path behaviour); SQLite does not enforce foreign keys. On Genero 5 with
   Informix, `dbmifx_9` running on the CSDK 15 libraries (the only pairing available) reports
   `sqlca.sqlerrd` wrongly even for static SQL, so the generated key and row counts fail there;
   Genero 5 with the supported CSDK 4.x is untested.
3. **GAS level (`tests/gas_write_test.sh`, needs a running service, not part of `make test`):**
   statuses and headers for each verb (`201` + `Location`, `204`, `OData-Version`), the `405`
   message, `PATCH` on a pass-through dispatcher, lower-case request headers, and the documented
   platform responses for bad bodies.

---

## 13. Out of scope and follow-ups

- **`ETag` / `If-Match`.** v1 issues no ETags, so `If-Match` can only be `*` (§3). A follow-up adds
  an `"etag"` property list per entity, `@odata.etag` and an `ETag` header on single-entity `GET`,
  `If-Match` comparison with `412`, and optional `428`. It changes the read path, so it is kept
  separate. The write context already carries what it needs.
- **`$batch` change sets.** `atomicityGroup` maps to one outer transaction around several
  `ODataWrite.execute` calls; the pipeline takes a flag for "already in a transaction". Until then a write
  sub-request stays `405`.
- **`OData-Version` on `GET`.** Now possible through a returned header (§2); a small separate change.
- **Capabilities annotations** (`InsertRestrictions`, `UpdateRestrictions`, `DeleteRestrictions`)
  in `$metadata`, so clients can see which sets are writable. Today every set implicitly looks
  writable to a client that honours the vocabulary defaults.
- Not planned: deep insert / update, `@odata.bind`, upsert, `Prefer: return=…`, media entities,
  actions, `$ref`, bulk / delta.

### Risks
- **R1, `DateTimeOffset` binding.** *Resolved.* The typed `DATETIME YEAR TO FRACTION(5)` bind
  works on Informix, PostgreSQL, MariaDB, Oracle and SQLite (§12).
- **R2, `Allow` on `405`.** *Resolved as a limitation.* BDL cannot attach a header to an error
  response (§2), so the allowed methods are in the message. Worth a GAS enhancement request.
- **R3, `PATCH` through GAS.** Needs a dispatcher that passes it through (6.00.05 does); older
  builds answer `501`. Worth a GAS issue.
- **R4, foreign-key and check `sqlcode`s** (`-691`, `-692`, `-530`). *Resolved.* Measured: the same
  codes on Informix, PostgreSQL and Oracle; MariaDB maps the foreign key but reports a check
  violation as `-6372` (read from `sqlerrd[2]`, `classifyDriverError`); SQLite has no foreign-key
  enforcement by default.
- **R5, Informix with Genero 5.** Open. See §12.

---

## 14. Decisions for review

1. **Staging.** This change is the core above; `ETag` / `If-Match` and `$batch` change sets are
   separate follow-ups. (Alternative: bring ETag in now.)
2. **Callback surface.** *Settled.* One function type and one result record for every hook
   (§7). Hooks are registered per entity, phase and, optionally, operation, so the author can use
   one function that switches on `req.operation` or one function per operation.
3. **Naming.** *Settled.* The library's conventions (`T_ODataWriteContext`, …), see §11.
4. **Override.** *Settled.* The generic `INSERT` / `UPDATE` / `DELETE` is the default of an
   `EXECUTE` phase, and a hook registered there overrides it, per entity and operation (§7), with
   the same function type and result record as every other hook.
