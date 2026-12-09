#+ ODataDiff: engine-differential harness for odatalib.
#+
#+ Runs a battery of OData requests (a ~-delimited cases file) through the library pipeline
#+ (ODataQuery.parse -> ODataProvider.fetch -> ODataExpand.apply) against whichever database
#+ the FGLPROFILE maps the given name to, and prints every result row as JSON, one line per
#+ row. Run it once per engine and diff the two outputs.
#+
#+ This is the pipeline ODataService runs for a GET, equivalent to it for collection requests
#+ when no authorizer is registered: the service also calls ODataAuth.authorizeFilterNav and
#+ ODataExpand.applyAuthorized, which this harness skips (it uses the trusted
#+ ODataExpand.apply). A "key" case calls ODataProvider.fetchByKeys with a simplified key
#+ parser (see parseKeyParts) and cannot carry $expand, which the service allows there.
#+
#+ usage: fglrun ODataDiff.42m <database> <config.odata> <cases.txt>
#+        (or: make test-differential; the cases files and configs are in tests/diff,
#+        described in tests/diff/README.md)
#+
#+ Output: "### <label>" per case, then "ok count=N rows=N hasMore=B" and one JSON line per
#+ row, or "ERR <code>: <message>" when the pipeline reports an error. The cases file is
#+ "~"-delimited: kind~label~entity~select~filter~top~skip~count~orderby~expand~apply
#+ for a collection ("coll") case (11 fields), kind~label~entity~keyText for a key lookup
#+ ("key", 4 fields). A line with another field count or kind is reported as
#+ "ERR BadCase" under "### line N" and counted as an error.
IMPORT util
IMPORT FGL com.fourjs.odatalib.ODataTypes
IMPORT FGL com.fourjs.odatalib.ODataConfig
IMPORT FGL com.fourjs.odatalib.ODataQuery
IMPORT FGL com.fourjs.odatalib.ODataProvider
IMPORT FGL com.fourjs.odatalib.ODataExpand

#+ One line of the cases file. A "-" in the file means the option was not supplied.
PRIVATE TYPE tCase RECORD
   kind       STRING,
   caseLabel  STRING,
   entityName STRING,
   keyText    STRING,
   selectList STRING,
   filterExpr STRING,
   topRows    STRING,
   skipRows   STRING,
   countFlag  STRING,
   sortExpr   STRING,
   expandExpr STRING,
   applyExpr  STRING
END RECORD

PRIVATE CONSTANT cCollFields = 11
PRIVATE CONSTANT cKeyFields = 4

PRIVATE DEFINE errorCases INTEGER
PRIVATE DEFINE totalCases INTEGER

MAIN
   VAR dbName STRING = arg_val(1)
   VAR configPath STRING = arg_val(2)
   VAR casesPath STRING = arg_val(3)
   VAR ch base.Channel = base.Channel.create()
   VAR line STRING
   VAR lineNumber INTEGER
   VAR problem STRING
   VAR rec tCase

   IF casesPath IS NULL THEN
      DISPLAY "usage: fglrun ODataDiff.42m <database> <config.odata> <cases.txt>"
      EXIT PROGRAM 2
   END IF
   TRY
      CONNECT TO dbName
   CATCH
      DISPLAY SFMT("FATAL: CONNECT TO %1 failed: %2 %3", dbName, sqlca.sqlcode, SQLERRMESSAGE)
      EXIT PROGRAM 3
   END TRY
   DISPLAY SFMT("# database=%1 driver=%2", dbName, fgl_db_driver_type())
   IF NOT ODataConfig.loadConfigFromFile(configPath) THEN
      DISPLAY SFMT("FATAL: cannot load config %1", configPath)
      EXIT PROGRAM 2
   END IF

   CALL ch.openFile(casesPath, "r")
   WHILE TRUE
      LET line = ch.readLine()
      IF ch.isEof() THEN
         EXIT WHILE
      END IF
      LET lineNumber = lineNumber + 1
      IF line.getLength() == 0 OR line.getCharAt(1) == "#" THEN
         CONTINUE WHILE
      END IF
      LET totalCases = totalCases + 1
      CALL parseCase(line) RETURNING rec.*, problem
      IF problem IS NOT NULL THEN
         DISPLAY SFMT("### line %1", lineNumber)
         CALL reportError("BadCase", problem)
         CONTINUE WHILE
      END IF
      DISPLAY SFMT("### %1", rec.caseLabel)
      TRY
         IF rec.kind == "key" THEN
            CALL runKeyCase(rec)
         ELSE
            CALL runCollectionCase(rec)
         END IF
      CATCH
         LET errorCases = errorCases + 1
         DISPLAY SFMT("EXC status=%1 sqlcode=%2 %3", status, sqlca.sqlcode, err_get(status))
      END TRY
   END WHILE
   CALL ch.close()
   DISCONNECT CURRENT
   DISPLAY SFMT("# cases=%1 errors=%2", totalCases, errorCases)
END MAIN

#+ Split one cases-file line on "~" into a tCase. "-" becomes NULL. Returns the record and
#+ NULL, or the record and a message when the line has an unknown kind or the wrong number
#+ of fields (a shifted column would otherwise run a different request than the one written).
PRIVATE FUNCTION parseCase(line STRING) RETURNS (tCase, STRING)
   VAR rec tCase
   VAR items DYNAMIC ARRAY OF STRING
   VAR expected INTEGER
   VAR i INTEGER
   CALL splitFields(line, items)
   LET rec.kind = items[1]
   CASE rec.kind
      WHEN "coll"
         LET expected = cCollFields
      WHEN "key"
         LET expected = cKeyFields
      OTHERWISE
         RETURN rec, SFMT("unknown case kind '%1' (expected coll or key)", rec.kind)
   END CASE
   IF items.getLength() != expected THEN
      RETURN rec, SFMT("a %1 case needs %2 fields separated by ~, found %3",
            rec.kind, expected, items.getLength())
   END IF
   FOR i = 2 TO items.getLength()
      LET items[i] = dashToNull(items[i])
   END FOR
   LET rec.caseLabel = items[2]
   LET rec.entityName = items[3]
   IF rec.kind == "key" THEN
      LET rec.keyText = items[4]
      RETURN rec, NULL
   END IF
   LET rec.selectList = items[4]
   LET rec.filterExpr = items[5]
   LET rec.topRows = items[6]
   LET rec.skipRows = items[7]
   LET rec.countFlag = items[8]
   LET rec.sortExpr = items[9]
   LET rec.expandExpr = items[10]
   LET rec.applyExpr = items[11]
   RETURN rec, NULL
END FUNCTION

#+ Split a line on "~", keeping empty fields so that every column stays in its position
#+ (base.StringTokenizer drops them and shifts the later columns left).
PRIVATE FUNCTION splitFields(line STRING, items DYNAMIC ARRAY OF STRING) RETURNS ()
   VAR startPos INTEGER = 1
   VAR sepPos INTEGER
   VAR endPos INTEGER
   CALL items.clear()
   WHILE TRUE
      LET sepPos = line.getIndexOf("~", startPos)
      IF sepPos == 0 THEN
         LET endPos = line.getLength()
      ELSE
         LET endPos = sepPos - 1
      END IF
      IF endPos < startPos THEN
         LET items[items.getLength() + 1] = NULL
      ELSE
         LET items[items.getLength() + 1] = line.subString(startPos, endPos)
      END IF
      IF sepPos == 0 THEN
         EXIT WHILE
      END IF
      LET startPos = sepPos + 1
   END WHILE
END FUNCTION

PRIVATE FUNCTION dashToNull(text STRING) RETURNS STRING
   IF text == "-" THEN
      RETURN NULL
   END IF
   RETURN text
END FUNCTION

#+ A collection request: the sequence ODataService runs for an entity-set GET, without the
#+ authorizer calls (see the header).
PRIVATE FUNCTION runCollectionCase(rec tCase) RETURNS ()
   VAR ent ODataTypes.T_ODataEntity
   VAR found BOOLEAN
   VAR q ODataTypes.T_ODataQuery
   VAR r ODataTypes.T_ODataResult
   VAR expandOk BOOLEAN
   VAR expandCode STRING
   VAR expandMsg STRING

   CALL ODataConfig.findEntity(rec.entityName) RETURNING ent.*, found
   IF NOT found THEN
      CALL reportError("NotFound", "unknown entity " || rec.entityName)
      RETURN
   END IF
   LET q = ODataQuery.parse(rec.selectList, rec.filterExpr, rec.topRows, rec.skipRows,
         rec.countFlag, rec.sortExpr, rec.expandExpr, rec.applyExpr)
   IF NOT q.ok THEN
      CALL reportError(q.errorCode, q.errorMessage)
      RETURN
   END IF
   IF q.expandRoots.getLength() > 0 THEN
      LET q.selectList = ODataExpand.ensureJoinKeys(ent, q, q.selectList)
   END IF
   LET r = ODataProvider.fetch(ent, q)
   IF NOT r.ok THEN
      CALL reportError(r.errorCode, r.errorMessage)
      RETURN
   END IF
   IF q.expandRoots.getLength() > 0 THEN
      CALL ODataExpand.apply(ent, q, r.rows) RETURNING expandOk, expandCode, expandMsg
      IF NOT expandOk THEN
         CALL reportError(expandCode, expandMsg)
         RETURN
      END IF
   END IF
   CALL printRows(r)
END FUNCTION

#+ A single-entity request: "name=value,name=value" for a composite key, or a bare value.
PRIVATE FUNCTION runKeyCase(rec tCase) RETURNS ()
   VAR ent ODataTypes.T_ODataEntity
   VAR found BOOLEAN
   VAR r ODataTypes.T_ODataResult
   VAR parts DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart

   CALL ODataConfig.findEntity(rec.entityName) RETURNING ent.*, found
   IF NOT found THEN
      CALL reportError("NotFound", "unknown entity " || rec.entityName)
      RETURN
   END IF
   CALL parseKeyParts(rec.keyText, parts)
   LET r = ODataProvider.fetchByKeys(ent, parts)
   IF NOT r.ok THEN
      CALL reportError(r.errorCode, r.errorMessage)
      RETURN
   END IF
   IF r.rows.getLength() == 0 THEN
      CALL reportError("NotFound", "no row for key " || rec.keyText)
      RETURN
   END IF
   CALL printRows(r)
END FUNCTION

#+ Split "name=value,name=value" into key parts. This is a simplified stand-in for
#+ ODataService.parseKeyPredicate, which is private and so cannot be called from here. It does
#+ not trim, does not strip the quotes from a '...' string value and splits on every comma,
#+ so it is only faithful for numeric keys (all current "key" cases are numeric). A string
#+ key such as 'AB-1' would reach the provider with its quotes, which the service does not do.
PRIVATE FUNCTION parseKeyParts(
      keyText STRING, parts DYNAMIC ARRAY OF ODataTypes.T_ODataKeyPart) RETURNS ()
   VAR tok base.StringTokenizer = base.StringTokenizer.create(keyText, ",")
   VAR seg STRING
   VAR eq INTEGER
   VAR n INTEGER
   WHILE tok.hasMoreTokens()
      LET seg = tok.nextToken()
      LET n = parts.getLength() + 1
      LET eq = seg.getIndexOf("=", 1)
      IF eq > 0 THEN
         LET parts[n].name = seg.subString(1, eq - 1)
         LET parts[n].value = seg.subString(eq + 1, seg.getLength())
      ELSE
         LET parts[n].name = ""
         LET parts[n].value = seg
      END IF
   END WHILE
END FUNCTION

PRIVATE FUNCTION printRows(r ODataTypes.T_ODataResult) RETURNS ()
   VAR i INTEGER
   VAR rowObj util.JSONObject
   DISPLAY SFMT("ok count=%1 rows=%2 hasMore=%3", r.count, r.rows.getLength(), r.hasMore)
   FOR i = 1 TO r.rows.getLength()
      LET rowObj = r.rows.get(i)
      DISPLAY SFMT("  %1", rowObj.toString())
   END FOR
END FUNCTION

PRIVATE FUNCTION reportError(code STRING, message STRING) RETURNS ()
   LET errorCases = errorCases + 1
   DISPLAY SFMT("ERR %1: %2", code, message)
END FUNCTION
