## A small SQL-like query layer on top of `ydbser`'s object serialization.
##
## A record is one tree (`^Customer(1, ...)`), so a table is the set of nodes
## with a fixed key depth below a global. Fields marked with the `{.INDEX.}`
## pragma additionally live in `^<Table><FIELD>(value, record key...)`, which
## lets the query layer answer equality and prefix lookups and `ORDER BY` walks
## without scanning the table.
##
## Typed builder (compile time checked field names and values):
##
## .. code-block:: nim
##   for city in select(City).where(name == "Zerbst").orderBy(name).limit(10):
##     echo city
##
## Text form (field names and value types are still checked at compile time):
##
## .. code-block:: nim
##   for city in sql(City, "WHERE name LIKE 'Zu%' ORDER BY name DESC LIMIT 5"):
##     echo city
##
## Supported predicates: `==`, `!=`, `<`, `<=`, `>`, `>=`, `startsWith`,
## `contains` and their conjunction with `and`. Disjunctions and joins are not
## supported.

import std/[algorithm, macros, options, sets, strutils]

import ydbimpl
import ydbtypes
import ydbser

type
  CompareOp* = enum
    ## The comparison of a `where` predicate.
    coEq, coNe, coLt, coLe, coGt, coGe, coStartsWith, coContains, coEndsWith
    coLike          ## SQL `LIKE` pattern (`%` = any run, `_` = one character)

  RowTest*[T] = proc (row: T): bool {.closure.}

  Condition*[T] = object
    ## One `where` predicate.
    field*: string        ## field name, e.g. "name"
    op*: CompareOp
    value*: string        ## canonical text of the value (used for index lookups)
    test*: RowTest[T]     ## the predicate itself

  OrderBy*[T] = object
    ## One `orderBy` key.
    field*: string
    descending*: bool
    cmp*: proc (a, b: T): int {.closure.}

  Select*[T] = object
    ## A query: table (`globalName`), filters, ordering and paging.
    globalName*: string       ## data global, e.g. "^Customer"
    keyDepth*: int            ## number of subscripts of a record key
    prefix*: seq[string]      ## restrict a scan to this subtree
    conditions*: seq[Condition[T]]
    order*: seq[OrderBy[T]]
    limitV*: int
    offsetV*: int

const NoLimit* = -1

#-----------------------------
# Type helpers
#-----------------------------

func toFieldValue*[T](x: T, text: string): T =
  ## Converts the text of a query value to the type of `x` (which is only used
  ## for its type). Raises `ValueError` for malformed numbers.
  when T is string:
    text
  elif T is char:
    (if text.len > 0: text[0] else: '\0')
  elif T is bool:
    text == "true" or text == "1"
  elif T is enum:
    (if text.len == 0: low(T) else: T(parseInt(text)))
  elif T is SomeInteger:
    parseInt(text).T
  elif T is SomeFloat:
    parseFloat(text).T
  else:
    {.error: "ydbsql: this field type cannot be used in a query".}

func toFieldValue*[T](x: seq[T], text: string): T =
  ## A sequence field compares by element, so the query value has the element
  ## type.
  toFieldValue(default(T), text)

func toFieldValue*(x: Option[string], text: string): string =
  ## An optional field compares against its value.
  text

func indexFieldNames(T: typedesc): seq[string] =
  ## The names of the `{.INDEX.}` fields of `T`.
  for name, value in fieldPairs(default(T)):
    when value.hasCustomPragma(INDEX):
      result.add name

# The generated predicates call these helpers so that a query does not depend
# on what the caller imports, and so that a *sequence* field compares by
# element - which is what the index stores for it.

func fieldEquals*[T](fieldValue, value: T): bool =
  ## `field == value` for a scalar field.
  fieldValue == value

func fieldEquals*[T](fieldValue: seq[T], value: T): bool =
  ## For a sequence field: true when any element equals `value`.
  for x in fieldValue:
    if x == value: return true

func fieldNotEquals*[T](fieldValue, value: T): bool =
  ## `field != value` for a scalar field.
  fieldValue != value

func fieldNotEquals*[T](fieldValue: seq[T], value: T): bool =
  ## For a sequence field: true when no element equals `value`.
  not fieldEquals(fieldValue, value)

func fieldStartsWith*(fieldValue: string, prefix: string): bool =
  fieldValue.startsWith(prefix)

func fieldEndsWith*(fieldValue: string, suffix: string): bool =
  fieldValue.endsWith(suffix)

func fieldContains*[T](fieldValue: seq[T], value: T): bool =
  fieldEquals(fieldValue, value)

func fieldContains*(fieldValue: string, value: string): bool =
  value in fieldValue

func likeMatch*(value, pattern: string): bool =
  ## SQL style `LIKE`: `%` matches any run of characters (including none), `_`
  ## matches exactly one. Case sensitive.
  var v = 0
  var p = 0
  var starP = -1        # pattern position of the last `%`
  var starV = 0         # value position it was matched at
  while v < value.len:
    if p < pattern.len and (pattern[p] == '_' or pattern[p] == value[v]):
      inc v
      inc p
    elif p < pattern.len and pattern[p] == '%':
      starP = p
      starV = v
      inc p
    elif starP >= 0:                # backtrack: let the last `%` eat one more
      inc starV
      v = starV
      p = starP + 1
    else:
      return false
  while p < pattern.len and pattern[p] == '%': inc p
  p == pattern.len

func likeIndexPrefix*(pattern: string): string =
  ## The literal prefix of a `LIKE` pattern, i.e. what an index can be walked
  ## with: `"Zur%"` -> `"Zur"`, `"Zurich"` -> `"Zurich"`, `"%heim%"` -> `""`
  ## (no index support).
  for i, c in pattern:
    if c == '%' or c == '_':
      return pattern[0 ..< i]
  pattern

func fieldLike*(fieldValue: string, pattern: string): bool =
  ## `field LIKE pattern`.
  likeMatch(fieldValue, pattern)

func fieldLike*(fieldValue: seq[string], pattern: string): bool =
  ## For a sequence field: true when any element matches `pattern`.
  for x in fieldValue:
    if likeMatch(x, pattern): return true

func conditionValue*[T](op: CompareOp, value: T): string =
  ## The text a condition keeps for index lookups: the canonical index value or
  ## - for `like` - the literal pattern prefix that can be walked.
  when T is string:
    if op == coLike: likeIndexPrefix(value) else: indexValueOf(value)
  else:
    indexValueOf(value)

func dataGlobal(globalName: string): string =
  if globalName.startsWith("^"): globalName else: "^" & globalName

func signature(subs: seq[string]): string =
  ## Identity of a record key, for de-duplication.
  subs.join("\x00")

#-----------------------------
# Query construction
#-----------------------------

proc select*[T: object](globalName: string = $typeof(T), keyDepth: int = 1,
                        prefix: seq[string] = @[]): Select[T] =
  ## Starts a query over the records of `T`.
  ##
  ## `keyDepth` is the number of subscripts of a record key (`2` for records
  ## saved as `saveObject(@[country, city], obj)`); `prefix` restricts a scan
  ## to a subtree. Index lookups always use the exact stored record key.
  Select[T](globalName: globalName, keyDepth: keyDepth, prefix: prefix,
            limitV: NoLimit)

proc select*[T: object](_: typedesc[T], keyDepth: int = 1,
                        prefix: seq[string] = @[]): Select[T] =
  ## Starts a query over the records of `T`, e.g. `select(Person)`.
  select[T]($typeof(T), keyDepth, prefix)

proc limit*[T](s: Select[T], n: int): Select[T] =
  ## Take at most `n` rows.
  result = s
  result.limitV = n

proc offset*[T](s: Select[T], n: int): Select[T] =
  ## Skip the first `n` rows.
  result = s
  result.offsetV = n

proc unpackCond(n: NimNode): tuple[field: string, op: CompareOp, value: NimNode] =
  ## `field == value`, `field.startsWith(x)`, `startsWith(field, x)`, ...
  case n.kind
  of nnkPar:
    if n.len != 1:
      error("ydbsql: unsupported condition", n)
    unpackCond(n[0])
  of nnkInfix:
    let op = case n[0].strVal
      of "==": coEq
      of "!=": coNe
      of "<": coLt
      of "<=": coLe
      of ">": coGt
      of ">=": coGe
      else: error("ydbsql: unsupported operator '" & n[0].strVal & "'", n)
    if n[1].kind != nnkIdent:
      error("ydbsql: the left hand side of a condition must be a field name", n[1])
    (n[1].strVal, op, n[2])
  of nnkCall, nnkCommand:
    # `field like pattern` is parsed as a command call: `Command(field,
    # Command(like, pattern))`.
    if n.len == 2 and n[0].kind == nnkIdent and
       n[1].kind in {nnkCall, nnkCommand} and n[1][0].eqIdent("like"):
      if n[1].len != 2:
        error("ydbsql: `like` expects a pattern", n)
      let pattern = n[1][1]
      if pattern.kind == nnkInfix and pattern[0].eqIdent("or"):
        error("ydbsql: `or` is not supported - use `and` or separate queries",
              pattern)
      return (n[0].strVal, coLike, pattern)
    var opName, field, value: NimNode
    if n[0].kind == nnkDotExpr:
      (opName, field, value) = (n[0][1], n[0][0], n[1])
    elif n.len == 3:
      (opName, field, value) = (n[0], n[1], n[2])
    else:
      error("ydbsql: unsupported condition", n)
    if field.kind != nnkIdent:
      error("ydbsql: the left hand side of a condition must be a field name", field)
    let op = case opName.strVal
      of "startsWith": coStartsWith
      of "contains": coContains
      of "endsWith": coEndsWith
      of "like": coLike
      else: error("ydbsql: unsupported operator '" & opName.strVal & "'", n)
    (field.strVal, op, value)
  else:
    error("ydbsql: unsupported condition", n)

proc rowTypeOf(s: NimNode): NimNode =
  ## `T` of a `Select[T]` expression.
  let t = s.getTypeInst()
  if t.kind != nnkBracketExpr or t.len != 2:
    error("ydbsql: expected a Select[T] query", s)
  t[1]

proc opIdent(op: CompareOp): NimNode =
  ## The `CompareOp` symbol, bound to this module so that the generated code
  ## does not depend on what the caller imports.
  case op
  of coEq: bindSym"coEq"
  of coNe: bindSym"coNe"
  of coLt: bindSym"coLt"
  of coLe: bindSym"coLe"
  of coGt: bindSym"coGt"
  of coGe: bindSym"coGe"
  of coStartsWith: bindSym"coStartsWith"
  of coContains: bindSym"coContains"
  of coEndsWith: bindSym"coEndsWith"
  of coLike: bindSym"coLike"

proc lambdaOf(returnType: NimNode, params: openArray[NimNode],
              body: NimNode): NimNode =
  ## AST of `proc (params): returnType = body`.
  ##
  ## A lambda cannot be written inside a `quote` block (an interpolated type is
  ## not valid in a parameter list) and `newProc` does not produce a valid
  ## `nnkLambda`, so the node is assembled here.
  var formal = newNimNode(nnkFormalParams).add(returnType)
  for p in params: formal.add p
  newTree(nnkLambda, newEmptyNode(), newEmptyNode(), newEmptyNode(),
          formal, newEmptyNode(), newEmptyNode(), body)

proc testLambda(T, testBody: NimNode): NimNode =
  ## AST of `proc (row: T): bool`.
  lambdaOf(ident"bool", [newIdentDefs(ident"row", T)], newStmtList(testBody))

proc cmpLambda(T, cmpBody: NimNode): NimNode =
  ## AST of `proc (a, b: T): int`.
  lambdaOf(ident"int",
           [newIdentDefs(ident"a", T), newIdentDefs(ident"b", T)],
           newStmtList(cmpBody))

proc testExpression(op: CompareOp, row, value: NimNode, field: string):
    NimNode =
  ## `row.field <op> value`, type checked by the compiler.
  ##
  ## The comparisons go through `fieldEquals` & co, so that a `seq` field is
  ## compared element wise (matching what the index stores).
  let access = newDotExpr(row, ident(field))
  case op
  of coStartsWith: newCall(bindSym"fieldStartsWith", access, value)
  of coContains: newCall(bindSym"fieldContains", access, value)
  of coEndsWith: newCall(bindSym"fieldEndsWith", access, value)
  of coLike: newCall(bindSym"fieldLike", access, value)
  of coEq: newCall(bindSym"fieldEquals", access, value)
  of coNe: newCall(bindSym"fieldNotEquals", access, value)
  else:
    let cmp = newCall(ident"cmp", access, value)
    let sym = case op
      of coLt: "<"
      of coLe: "<="
      of coGt: ">"
      else: ">="
    newCall(ident(sym), cmp, newLit(0))

proc isLikeCommand(n: NimNode): bool =
  ## `field like pattern` parses as `Command(field, Command(like, pattern))`.
  n.kind in {nnkCall, nnkCommand} and n.len == 2 and n[0].kind == nnkIdent and
    n[1].kind in {nnkCall, nnkCommand} and n[1].len == 2 and
    n[1][0].eqIdent("like")

proc rewrapLike(field, e: NimNode): NimNode =
  ## Turns the `and` chain `e` - which Nim built from `field like p and rest` -
  ## into `like(field, p) and rest`: the leftmost operand is the pattern.
  if e.kind == nnkInfix and e[0].eqIdent("and"):
    newTree(nnkInfix, ident"and", rewrapLike(field, e[1]), e[2])
  elif e.kind == nnkInfix and e[0].eqIdent("or"):
    error("ydbsql: `or` is not supported - use `and` or separate queries", e)
  else:
    newCall(ident"like", field, e)

proc normalizeCond(n: NimNode): NimNode =
  ## Nim parses `field like "p" and rest` as `field(like("p" and rest))`, so the
  ## conjunction ends up *inside* the pattern. Rewrite it to
  ## `like(field, "p") and rest` so `and` can be split at the top level.
  ##
  ## This is why `where(city like "%ade%" and iso3 == "DEU")` works.
  if isLikeCommand(n) and n[1][1].kind == nnkInfix and
     n[1][1][0].eqIdent("and"):
    rewrapLike(n[0], n[1][1])
  else:
    n

proc splitCond(n: NimNode, parts: var seq[NimNode]) =
  ## Flattens `a and b and c` into its parts.
  ##
  ## `field like "p"` is a command call, so Nim parses `field like "p" and rest`
  ## as `field(like("p" and rest))` - `normalizeCond` repairs that, and the
  ## recursion then finds the `and` of the enclosing expression.
  let m = normalizeCond(n)
  if m.kind == nnkInfix and m[0].eqIdent("and"):
    splitCond(m[1], parts)
    splitCond(m[2], parts)
  elif m.kind == nnkInfix and m[0].eqIdent("or"):
    error("ydbsql: `or` is not supported - use `and` or separate queries", m)
  else:
    parts.add m

macro where*(s: typed, cond: untyped): untyped =
  ## Adds predicates to a query, e.g. `where(q, age > 30 and name == "Bob")`.
  let T = rowTypeOf(s)
  var parts: seq[NimNode]
  splitCond(cond, parts)

  let resSym = genSym(nskVar, "res")
  var body = newStmtList()
  for part in parts:
    let (field, op, valueExpr) = unpackCond(part)
    let fieldLit = newLit(field)
    let opNode = opIdent(op)
    let valueSym = genSym(nskLet, "queryValue")
    let test = testLambda(T, testExpression(op, ident"row", valueSym, field))
    body.add quote do:
      block:
        let `valueSym` = `valueExpr`
        `resSym`.conditions.add Condition[`T`](
          field: `fieldLit`,
          op: `opNode`,
          value: conditionValue(`opNode`, `valueSym`),
          test: `test`)
  result = quote do:
    block:
      var `resSym` = `s`
      `body`
      `resSym`

proc buildOrderBy(s, field: NimNode, descending: bool): NimNode =
  let T = rowTypeOf(s)
  if field.kind != nnkIdent:
    error("ydbsql: `orderBy` expects a field name", field)
  let name = field.strVal
  let (lhs, rhs) =
    if descending: (newDotExpr(ident"b", ident(name)), newDotExpr(ident"a", ident(name)))
    else: (newDotExpr(ident"a", ident(name)), newDotExpr(ident"b", ident(name)))
  let cmpFn = cmpLambda(T, newCall(ident"cmp", lhs, rhs))
  let nameLit = newLit(name)
  let descLit = newLit(descending)
  result = quote do:
    block:
      var res = `s`
      res.order.add OrderBy[`T`](field: `nameLit`,
                                 descending: `descLit`,
                                 cmp: `cmpFn`)
      res

macro orderBy*(s: typed, field: untyped): untyped =
  ## Sorts the result by `field` (ascending).
  buildOrderBy(s, field, false)

macro orderByDesc*(s: typed, field: untyped): untyped =
  ## Sorts the result by `field` (descending).
  buildOrderBy(s, field, true)

#-----------------------------
# Traversal
#-----------------------------

iterator recordKeys*(globalName: string, prefix: seq[string] = @[],
                     keyDepth: int = 1): seq[string] =
  ## The key of every record of `globalName`: all nodes whose key has exactly
  ## `keyDepth` subscripts and starts with `prefix`.
  if keyDepth > prefix.len:
    let gbl = dataGlobal(globalName)

    var keys: seq[YdbKey]     # cursor key per open subscript level
    var chosen: seq[string]   # the chosen subscript per open level

    var first = initYdbKey(gbl)
    for s in prefix: first.addSub s
    first.addSub ""
    keys.add first
    chosen.add ""

    while keys.len > 0:
      var sub: string
      if ydb_subscript_next(keys[^1], sub) != YDB_OK:
        keys.setLen(keys.len - 1)          # level exhausted: backtrack
        chosen.setLen(chosen.len - 1)
        continue
      chosen[^1] = sub
      if prefix.len + keys.len == keyDepth:
        var key = prefix
        key.add chosen
        yield key
      else:
        var next = initYdbKey(gbl)         # descend one level
        for s in prefix: next.addSub s
        for s in chosen: next.addSub s
        next.addSub ""
        keys.add next
        chosen.add ""

func hasUsableIndex(c: Condition, indexed: seq[string]): bool =
  ## True when `c` can be answered from an index.
  c.field in indexed and (c.op in {coEq, coStartsWith} or
                           (c.op == coLike and c.value.len > 0))

iterator records*[T: object](s: Select[T]): (seq[string], T) =
  ## Every matching record as `(key, object)`, in traversal order.
  ##
  ## The traversal is chosen automatically: an `orderBy` on an indexed field
  ## walks that index (so `limit` stops early), otherwise an indexable
  ## predicate is used, and if neither applies the table is scanned.
  let indexed = indexFieldNames(T)
  var orderPos = -1
  for i in 0 ..< s.order.len:
    if s.order[i].field in indexed:
      orderPos = i
      break

  var skip = s.offsetV
  var emitted = 0

  template inPrefix(subs: seq[string]): bool =
    ## Index hits have to honour the scan prefix as well.
    block:
      var ok = true
      for i in 0 ..< s.prefix.len:
        if i >= subs.len or subs[i] != s.prefix[i]:
          ok = false
          break
      ok

  template visit(subs: seq[string]) =
    block:
      let row = (if inPrefix(subs): tryLoadObject[T](subs, s.globalName)
                 else: none(T))
      if row.isSome:
        var matches = true
        for c in s.conditions:
          if not c.test(row.get()):
            matches = false
            break
        if matches:
          if skip > 0:
            dec skip
          else:
            yield (subs, row.get())
            inc emitted

  template allDone: bool =
    s.limitV >= 0 and emitted >= s.limitV

  block search:
    if orderPos >= 0:
      let ob = s.order[orderPos]
      var seen: HashSet[string]
      for (_, subs) in indexAll[T](ob.field, s.globalName, ob.descending):
        # a seq field has one entry per value: keep the first (= lowest) one
        if not seen.containsOrIncl(signature(subs)):
          visit(subs)
        if allDone: break search
    else:
      var usedIndex = false
      for c in s.conditions:
        if hasUsableIndex(c, indexed):
          usedIndex = true
          if c.op == coEq:
            for subs in indexRecords[T](c.field, c.value, s.globalName):
              visit(subs)
              if allDone: break search
          else:
            var seen: HashSet[string]
            for subs in indexRecordsPrefix[T](c.field, c.value, s.globalName):
              if not seen.containsOrIncl(signature(subs)):
                visit(subs)
              if allDone: break search
          break
      if not usedIndex:
        for key in recordKeys(s.globalName, s.prefix, s.keyDepth):
          visit(key)
          if allDone: break search

#-----------------------------
# Result
#-----------------------------

iterator items*[T: object](s: Select[T]): T =
  ## The matching records, in traversal order.
  for (_, row) in s.records:
    yield row

proc all*[T: object](s: Select[T]): seq[T] =
  ## All matching records, sorted when the query has an `orderBy`.
  for (_, row) in s.records:
    result.add row
  if s.order.len > 0:
    let specs = s.order          # capture for the closure
    result.sort(proc (a, b: T): int =
      for ob in specs:
        result = ob.cmp(a, b)
        if result != 0: return)

proc count*[T: object](s: Select[T]): int =
  ## Number of matching records (no result seq is built).
  for (_, row) in s.records:
    inc result

proc first*[T: object](s: Select[T]): Option[T] =
  ## The first matching record (`none` when the query is empty).
  if s.order.len > 0:
    let rows = s.all
    if rows.len > 0: return some(rows[0])
  else:
    var one = s
    one.limitV = 1
    for (_, row) in one.records:
      return some(row)
  none(T)

proc deleteAll*[T: object](s: Select[T]): int =
  ## Deletes every matching record (including its index entries) and returns
  ## the number of deleted records.
  for (key, _) in s.records:
    deleteObject[T](key, s.globalName)
    inc result

#-----------------------------
# Text form
#-----------------------------

type
  TokKind = enum tkIdent, tkString, tkNumber, tkOp
  Token = object
    kind: TokKind
    text: string

  ParsedCond = object
    field: string
    op: CompareOp
    value: string
  ParsedQuery = object
    conds: seq[ParsedCond]
    order: seq[(string, bool)]      # (field, descending)
    limit: int
    offset: int

proc tokenize(q: string): seq[Token] =
  var i = 0
  while i < q.len:
    let c = q[i]
    if c in {' ', '\t', '\n', '\r'}:
      inc i
    elif c == '\'' or c == '"':
      let quote = c
      inc i
      var text: string
      while i < q.len:
        if q[i] == quote:
          if i + 1 < q.len and q[i + 1] == quote:   # doubled quote
            text.add quote
            inc i, 2
          else:
            inc i
            break
        else:
          text.add q[i]
          inc i
      result.add Token(kind: tkString, text: text)
    elif c in {'=', '<', '>', '!', '*'}:
      var op = $c
      inc i
      if i < q.len and q[i] in {'=', '>'} and c in {'<', '>', '!'}:
        op.add q[i]
        inc i
      result.add Token(kind: if op == "*": tkIdent else: tkOp, text: op)
    elif c.isDigit or (c == '-' and i + 1 < q.len and q[i + 1].isDigit):
      var text = ""
      while i < q.len and (q[i].isDigit or q[i] in {'.', 'e', 'E', '-', '+'}):
        text.add q[i]
        inc i
      result.add Token(kind: tkNumber, text: text)
    elif c.isAlphaAscii or c == '_':
      var text = ""
      while i < q.len and (q[i].isAlphaNumeric or q[i] in {'_', '.', '^'}):
        text.add q[i]
        inc i
      result.add Token(kind: tkIdent, text: text)
    else:
      raise newException(ValueError, "ydbsql: unexpected character '" & $c & "'")

proc parseQuery(q: string): ParsedQuery =
  ## Parses `[SELECT * FROM x] [WHERE c AND c ...] [ORDER BY f [DESC], ...]
  ## [LIMIT n] [OFFSET n]`.
  result.limit = NoLimit
  var toks = tokenize(q)
  var i = 0

  template peek(): Token = toks[i]
  template atEnd(): bool = i >= toks.len
  template next(): Token =
    (block:
      let t = toks[i]
      inc i
      t)
  template fail(msg: string) =
    raise newException(ValueError, "ydbsql: " & msg)

  if not atEnd and peek.kind == tkIdent and peek.text.toUpperAscii == "SELECT":
    inc i
    if not atEnd and (peek.text == "*"):
      inc i
    if not atEnd and peek.kind == tkIdent and peek.text.toUpperAscii == "FROM":
      inc i
      if atEnd or peek.kind != tkIdent: fail("a type name is expected after FROM")
      inc i                          # the type is given as the macro argument

  if not atEnd and peek.kind == tkIdent and peek.text.toUpperAscii == "WHERE":
    inc i
    while true:
      if atEnd or peek.kind != tkIdent: fail("a field name is expected")
      let field = next().text
      if atEnd: fail("an operator is expected after '" & field & "'")
      var op: CompareOp
      if peek.kind == tkOp:
        op = case next().text
          of "=", "==": coEq
          of "!=", "<>": coNe
          of "<": coLt
          of "<=": coLe
          of ">": coGt
          of ">=": coGe
          else: fail("unsupported operator")
      elif peek.kind == tkIdent and peek.text.toUpperAscii == "LIKE":
        inc i
        if atEnd or peek.kind != tkString: fail("a pattern is expected after LIKE")
        result.conds.add ParsedCond(field: field, op: coLike, value: next().text)
        if not atEnd and peek.kind == tkIdent and peek.text.toUpperAscii == "AND":
          inc i
          continue
        break
      else:
        fail("an operator is expected after '" & field & "'")
      if atEnd: fail("a value is expected")
      let value = next()
      if value.kind notin {tkString, tkNumber, tkIdent}:
        fail("a value is expected")
      result.conds.add ParsedCond(field: field, op: op, value: value.text)
      if not atEnd and peek.kind == tkIdent and peek.text.toUpperAscii == "AND":
        inc i
        continue
      break

  if not atEnd and peek.kind == tkIdent and peek.text.toUpperAscii == "ORDER":
    inc i
    if atEnd or peek.kind != tkIdent or peek.text.toUpperAscii != "BY":
      fail("BY is expected after ORDER")
    inc i
    while true:
      if atEnd or peek.kind != tkIdent: fail("a field name is expected after ORDER BY")
      let field = next().text
      var descending = false
      if not atEnd and peek.kind == tkIdent and peek.text.toUpperAscii in ["ASC", "DESC"]:
        descending = next().text.toUpperAscii == "DESC"
      result.order.add (field, descending)
      if not atEnd and peek.text == ",":
        inc i
        continue
      break

  if not atEnd and peek.kind == tkIdent and peek.text.toUpperAscii == "LIMIT":
    inc i
    if atEnd or peek.kind != tkNumber: fail("a number is expected after LIMIT")
    result.limit = parseInt(next().text)

  if not atEnd and peek.kind == tkIdent and peek.text.toUpperAscii == "OFFSET":
    inc i
    if atEnd or peek.kind != tkNumber: fail("a number is expected after OFFSET")
    result.offset = parseInt(next().text)

  if not atEnd:
    fail("unexpected '" & peek.text & "'")

macro sql*(T: typedesc, query: static string): untyped =
  ## Runs a text query against the records of `T`, e.g.
  ## `sql(City, "WHERE name LIKE 'Zu%' ORDER BY name DESC LIMIT 5")`.
  ##
  ## The field names and value types are checked at compile time.
  let parsed =
    try: parseQuery(query)
    except ValueError as e: error(e.msg)
  let rowType = T

  let qSym = genSym(nskVar, "q")
  var body = newStmtList()

  for c in parsed.conds:
    let lit = newLit(c.value)
    let fieldLit = newLit(c.field)
    let opNode = opIdent(c.op)
    # `default(T).field` - only used for its type, so that `toFieldValue`
    # converts the query text to the field type and a wrong field name is a
    # compile error.
    let defaultField = newDotExpr(newCall(ident"default", rowType),
                                  newIdentNode(c.field))
    let valueSym = genSym(nskLet, "queryValue")
    let test = testLambda(rowType,
                          testExpression(c.op, ident"row", valueSym, c.field))
    # a `LIKE` pattern is a string, everything else is converted to the field type
    let valueExpr =
      if c.op == coLike: lit
      else: newCall(bindSym"toFieldValue", defaultField, lit)
    body.add quote do:
      block:
        let `valueSym` = `valueExpr`
        `qSym`.conditions.add Condition[`rowType`](
          field: `fieldLit`,
          op: `opNode`,
          value: conditionValue(`opNode`, `valueSym`),
          test: `test`)

  for (field, descending) in parsed.order:
    let callee = if descending: bindSym"orderByDesc" else: bindSym"orderBy"
    body.add newAssignment(qSym, newCall(callee, qSym, newIdentNode(field)))

  if parsed.limit != NoLimit:
    body.add newAssignment(qSym, newCall(bindSym"limit", qSym, newLit(parsed.limit)))
  if parsed.offset > 0:
    body.add newAssignment(qSym, newCall(bindSym"offset", qSym, newLit(parsed.offset)))

  result = quote do:
    block:
      var `qSym` = select[`rowType`]()
      `body`
      `qSym`.all
