#!/usr/bin/env bash
#
# gas_write_test.sh - GAS-level check of the OData WRITE endpoints (POST, PATCH,
# PUT, DELETE): status codes, response headers, error bodies and the platform's
# own answers, none of which the in-memory suites (`make test`) can see because
# they run below the HTTP layer.
#
# It needs a running service that serves examples/northwind.odata with the
# examples/NorthwindRules callbacks (the SQLite example, examples/NorthwindService):
# Customers is writable, Orders is read-only, ALFKI has orders.
#
# Usage:
#   ODATA_URL=http://localhost/gas6/ws/r/<xcf>/northwind tests/gas_write_test.sh
#
#   ODATA_URL        root of the running service (required)
#   ODATA_SCOPES     value for the X-OData-Scopes header. Default grants read and
#                    write on Customers, and read / create / delete on Orders (which
#                    is read-only, so the write verbs must reach the 405 check
#                    rather than stop at authorization), as NorthwindAuth wants.
#   ODATA_CURL_OPTS  extra curl arguments, e.g. "-u user:password"
#   ODATA_SKIP_PATCH set to 1 to skip PATCH (a GAS dispatcher older than 6.00.05
#                    answers 501 before the request reaches the program)
#
# The script creates, changes and deletes a customer called "ZZTST" (and one whose
# key is O'B, to check a key with an apostrophe) and removes them at the end (also
# on failure). It exits non-zero if any check fails.
#
# Needs: bash, curl, python3 (only to read JSON).

set -u

: "${ODATA_URL:?set ODATA_URL to the service root, e.g. http://localhost/gas6/ws/r/<xcf>/northwind}"
BASE=${ODATA_URL%/}
SCOPES=${ODATA_SCOPES:-Customers.read,Customers.create,Customers.update,Customers.delete,Orders.read,Orders.create,Orders.delete}
CURL_OPTS=${ODATA_CURL_OPTS:-}

TMP=$(mktemp -d)
PASSED=0
FAILED=0

pass() { PASSED=$((PASSED + 1)); printf '  PASS  %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf '  FAIL  %s\n' "$1"; }

# req <method> <path> <outprefix> <json body or ""> [extra header]...
# Writes <outprefix>.body and <outprefix>.head; prints the HTTP status.
req() {
    local method=$1 path=$2 out=$3 body=$4
    shift 4
    local args=(-s -g --max-time 60 -o "$out.body" -D "$out.head" -w '%{http_code}'
        -X "$method" -H "X-OData-Scopes: $SCOPES")
    if [ -n "$body" ]; then
        args+=(-H 'Content-Type: application/json' -d "$body")
    fi
    local h
    for h in "$@"; do args+=(-H "$h"); done
    # shellcheck disable=SC2086
    curl "${args[@]}" $CURL_OPTS "$BASE/$path"
}

# header <outprefix> <name> -> the value of a response header (case-insensitive)
header() {
    tr -d '\r' <"$1.head" | awk -v n="$(printf '%s' "$2" | tr 'A-Z' 'a-z')" -F': ' \
        'tolower($1) == n { sub(/^[^:]*: /, ""); print; exit }'
}

# json_eval <file> <python expression over d>
json_eval() {
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2" 2>/dev/null
}

# expect <label> <got> <want>
expect() {
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}

cleanup() {
    req DELETE "Customers('ZZTST')" "$TMP/cleanup" "" >/dev/null 2>&1
    req DELETE "Customers('O''B')" "$TMP/cleanup2" "" >/dev/null 2>&1
    rm -rf "$TMP"
}
trap cleanup EXIT

echo "OData write endpoints at $BASE"

# --- reachability ---------------------------------------------------------
S=$(req GET "Customers('ALFKI')" "$TMP/g0" "")
if [ "$S" != 200 ]; then
    echo "  FATAL  GET Customers('ALFKI') returned $S: is ODATA_URL right, and is the sample data loaded?"
    exit 2
fi
req DELETE "Customers('ZZTST')" "$TMP/pre" "" >/dev/null   # a leftover from a failed run
req DELETE "Customers('O''B')" "$TMP/pre2" "" >/dev/null

# --- POST: create ---------------------------------------------------------
echo "create (POST)"
S=$(req POST "Customers" "$TMP/c1" '{"CustomerID":"zztst","CompanyName":"Test Co","Country":"Chile"}')
expect "POST returns 201" "$S" 201
expect "the business rule upper-cased the key" "$(json_eval "$TMP/c1.body" "d.get('CustomerID')")" "ZZTST"
expect "body is the stored entity" "$(json_eval "$TMP/c1.body" "d.get('Country')")" "Chile"
expect "body has @odata.context" "$(json_eval "$TMP/c1.body" "'@odata.context' in d")" "True"
LOC=$(header "$TMP/c1" Location)
case "$LOC" in *"/Customers('ZZTST')") pass "Location is the canonical entity URL" ;; *) fail "Location is the canonical entity URL (got '$LOC')" ;; esac
expect "OData-EntityId equals Location" "$(header "$TMP/c1" OData-EntityId)" "$LOC"
expect "OData-Version is 4.0" "$(header "$TMP/c1" OData-Version)" "4.0"
S=$(req GET "Customers('ZZTST')" "$TMP/g1" "")
expect "the new entity can be read back" "$S" 200

S=$(req POST "Customers" "$TMP/c2" '{"CustomerID":"zztst","CompanyName":"Dup","Country":"Chile"}')
expect "a duplicate key is 409" "$S" 409
expect "409 error code" "$(json_eval "$TMP/c2.body" "d['error']['code']")" "Conflict"
S=$(req POST "Customers" "$TMP/c3" '{"CustomerID":"ZZTS2","CompanyName":"No Country"}')
expect "a rule rejection is 400" "$S" 400
expect "the error names the property (target)" "$(json_eval "$TMP/c3.body" "d['error']['target']")" "Country"
S=$(req GET "Customers('ZZTS2')" "$TMP/g2" "")
expect "a rejected create left nothing behind" "$S" 404
S=$(req POST "Customers" "$TMP/c4" '{"CustomerID":"ZZTS3","Nme":"typo","Country":"X"}')
expect "an unknown property is 400" "$S" 400
expect "error target is the unknown property" "$(json_eval "$TMP/c4.body" "d['error']['target']")" "Nme"
S=$(req POST "Customers" "$TMP/c5" '{"CustomerID":"ZZTS4","Country":"X","Orders":[{"OrderID":1}]}')
expect "deep insert is 501" "$S" 501
S=$(req POST "Customers" "$TMP/c6" '{"CustomerID":"ZZTS5"')
case "$S" in 400|411) pass "malformed JSON is refused by the platform ($S)" ;; *) fail "malformed JSON is refused by the platform (got $S)" ;; esac

# --- 405 -------------------------------------------------------------------
echo "method gating"
S=$(req POST "Orders" "$TMP/m1" '{"OrderID":1}')
expect "POST to a read-only set is 405" "$S" 405
expect "405 code" "$(json_eval "$TMP/m1.body" "d['error']['code']")" "MethodNotAllowed"
case "$(json_eval "$TMP/m1.body" "d['error']['message']")" in *"Allowed methods: GET"*) pass "the 405 message lists the allowed methods" ;; *) fail "the 405 message lists the allowed methods" ;; esac
S=$(req DELETE "Orders(10248)" "$TMP/m2" "")
expect "DELETE on a read-only set is 405" "$S" 405
S=$(req POST "Customers('ZZTST')" "$TMP/m3" '{"Country":"X"}')
expect "POST to a single entity is 405" "$S" 405
S=$(req DELETE "Customers" "$TMP/m4" "")
expect "DELETE of a whole set is 405" "$S" 405
S=$(req PUT "Customers" "$TMP/m5" '{"CompanyName":"x","Country":"y"}')
expect "PUT to a whole set is 405" "$S" 405

# --- PATCH ----------------------------------------------------------------
echo "update (PATCH)"
if [ "${ODATA_SKIP_PATCH:-0}" = 1 ]; then
    echo "  SKIP  PATCH (ODATA_SKIP_PATCH=1)"
else
    S=$(req PATCH "Customers('ZZTST')" "$TMP/p1" '{"Country":"Peru"}')
    if [ "$S" = 501 ]; then
        fail "PATCH returned 501: the GAS dispatcher does not pass PATCH through (needs 6.00.05+); set ODATA_SKIP_PATCH=1 to skip"
    else
        expect "PATCH returns 204" "$S" 204
        expect "PATCH has an empty body" "$(wc -c <"$TMP/p1.body" | tr -d ' ')" "0"
        expect "PATCH carries OData-Version" "$(header "$TMP/p1" OData-Version)" "4.0"
        req GET "Customers('ZZTST')" "$TMP/g3" "" >/dev/null
        expect "PATCH changed the property" "$(json_eval "$TMP/g3.body" "d.get('Country')")" "Peru"
        expect "PATCH left the others alone" "$(json_eval "$TMP/g3.body" "d.get('CompanyName')")" "Test Co"
        S=$(req PATCH "Customers('NOSUCH')" "$TMP/p2" '{"Country":"Peru"}')
        expect "PATCH of a missing entity is 404 (no upsert)" "$S" 404
        S=$(req PATCH "Customers('ZZTST')" "$TMP/p3" '{"Country":"Peru"}' 'If-Match: W/"x"')
        expect "a specific If-Match is 412" "$S" 412
        S=$(req PATCH "Customers('ZZTST')" "$TMP/p4" '{"Country":"Peru"}' 'if-match: *')
        expect "a lower-case 'if-match: *' header is honoured" "$S" 204
        S=$(req PATCH "Customers('ZZTST')" "$TMP/p5" '{"Country":"Peru"}' 'If-None-Match: *')
        expect "If-None-Match: * on an existing entity is 412" "$S" 412
    fi
fi

# --- PUT ------------------------------------------------------------------
echo "replace (PUT)"
S=$(req PUT "Customers('ZZTST')" "$TMP/r1" '{"CompanyName":"Replaced Co","Country":"Brazil"}')
expect "PUT returns 204" "$S" 204
expect "PUT carries OData-Version" "$(header "$TMP/r1" OData-Version)" "4.0"
req GET "Customers('ZZTST')" "$TMP/g4" "" >/dev/null
expect "PUT replaced the entity" "$(json_eval "$TMP/g4.body" "d.get('CompanyName')")" "Replaced Co"
S=$(req PUT "Customers('ZZTST')" "$TMP/r2" '{"CompanyName":"No Country"}')
expect "PUT without a required value is 400" "$S" 400
S=$(req PUT "Customers('NOSUCH')" "$TMP/r3" '{"CompanyName":"x","Country":"y"}')
expect "PUT of a missing entity is 404 (no upsert)" "$S" 404

# --- DELETE ---------------------------------------------------------------
echo "delete (DELETE)"
S=$(req DELETE "Customers('ALFKI')" "$TMP/d1" "")
expect "a rule can veto a delete (409)" "$S" 409
req GET "Customers('ALFKI')" "$TMP/g5" "" >/dev/null
expect "the vetoed customer is still there" "$(json_eval "$TMP/g5.body" "d.get('CustomerID')")" "ALFKI"
S=$(req DELETE "Customers('ZZTST')" "$TMP/d2" "")
expect "DELETE returns 204" "$S" 204
expect "DELETE carries OData-Version" "$(header "$TMP/d2" OData-Version)" "4.0"
S=$(req GET "Customers('ZZTST')" "$TMP/g6" "")
expect "the deleted entity is gone" "$S" 404
S=$(req DELETE "Customers('ZZTST')" "$TMP/d3" "")
expect "DELETE of a missing entity is 404" "$S" 404

# --- a key with an apostrophe ---------------------------------------------
# The Location of a create doubles the quote (Customers('O''B') -> O%27%27B); the
# key predicate must undo that, or the entity can be created but never addressed.
echo "key with an apostrophe"
QBODY="{\"CustomerID\":\"o'b\",\"CompanyName\":\"Quote Co\",\"Country\":\"Chile\"}"
S=$(req POST "Customers" "$TMP/q1" "$QBODY")
expect "POST of a key with an apostrophe returns 201" "$S" 201
LOC=$(header "$TMP/q1" Location)
case "$LOC" in *"/Customers('O%27%27B')") pass "Location doubles the apostrophe" ;; *) fail "Location doubles the apostrophe (got '$LOC')" ;; esac
S=$(req GET "Customers${LOC##*/Customers}" "$TMP/q2" "")
expect "the Location URL can be read" "$S" 200
expect "the key is stored with a single apostrophe" "$(json_eval "$TMP/q2.body" "d.get('CustomerID')")" "O'B"
S=$(req GET "Customers('O''B')" "$TMP/q3" "")
expect "the literal key predicate Customers('O''B') can be read" "$S" 200
if [ "${ODATA_SKIP_PATCH:-0}" != 1 ]; then
    S=$(req PATCH "Customers('O''B')" "$TMP/q4" '{"Country":"Peru"}')
    expect "PATCH of a key with an apostrophe is 204" "$S" 204
fi
S=$(req PUT "Customers('O''B')" "$TMP/q5" '{"CompanyName":"Quote Two","Country":"Brazil"}')
expect "PUT of a key with an apostrophe is 204" "$S" 204
S=$(req DELETE "Customers('O''B')" "$TMP/q6" "")
expect "DELETE of a key with an apostrophe is 204" "$S" 204
S=$(req GET "Customers('O''B')" "$TMP/q7" "")
expect "the deleted entity is gone" "$S" 404

# --- authorization --------------------------------------------------------
echo "authorization"
SAVED=$SCOPES
SCOPES="Customers.read"
S=$(req POST "Customers" "$TMP/a1" '{"CustomerID":"ZZTS9","CompanyName":"x","Country":"y"}')
expect "create needs the create scope (403)" "$S" 403
S=$(req DELETE "Customers('ZZTST')" "$TMP/a2" "")
expect "delete needs the delete scope (403)" "$S" 403
SCOPES=""
S=$(req POST "Customers" "$TMP/a3" '{"CustomerID":"ZZTS9","CompanyName":"x","Country":"y"}')
expect "no credentials at all is 401" "$S" 401
SCOPES=$SAVED

# --- $batch stays read-only ----------------------------------------------
echo "batch"
S=$(req POST '$batch' "$TMP/b1" '{"requests":[{"id":"1","method":"POST","url":"Customers","body":{"CustomerID":"ZZTS8"}}]}')
expect "batch answers 200" "$S" 200
expect "a write inside a batch is reported as 405" "$(json_eval "$TMP/b1.body" "d['responses'][0]['status']")" "405"

echo
echo "write endpoints: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
