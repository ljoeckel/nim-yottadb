## A small SQL-like query layer on top of `ydbser`'s object serialization.
##
## A record is one tree (`^Customer(1, ...)`), so a table is the set of nodes
## with a fixed key depth below a global. Fields marked with the `{.INDEX.}`
## pragma additionally live in `^%<Type><FIELD>(value, record key...)`, which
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
## `contains`, `endsWith`, `like`, combined with `and`/`or` and parentheses.
## Field names may be nested (`home.city`); two tables can be joined on one
## field each:
##
## .. code-block:: nim
##   for (u, o) in select(User).join(Order, id == user_id):
##     echo u.name, " buys ", o.item
##
## `leftJoin`, `rightJoin` and `fullJoin` are the outer joins: they keep every
## row of one side (both sides for `fullJoin`) and yield `(left, Option[right])`,
## `(Option[left], right)` resp. `(Option[left], Option[right])`.

import std/[algorithm, macros, options, sets, strutils, tables]

import ydbimpl
import ydbtypes
import ydbser
import ydbgeo

type
  CompareOp* = enum
    ## The comparison of a `where` predicate.
    coEq, coNe, coLt, coLe, coGt, coGe, coStartsWith, coContains, coEndsWith
    coLike          ## SQL `LIKE` pattern (`%` = any run, `_` = one character)
    coIn            ## SQL `IN`: field equals one of a list of values
    coNotIn         ## SQL `NOT IN`
    coNotContains   ## negated membership (`value notin field`)
    coBetween       ## `field between low and high`
    coWithinRadius  ## GeoPoint within a distance of a center
    coWithinSquare  ## GeoPoint within a square around a center
    coWithinBox     ## GeoPoint inside a GeoBox

  CondSpec = tuple[field: string, op: CompareOp, value: NimNode,
                   extra: seq[NimNode]]

  RowTest*[T] = proc (row: T): bool {.closure.}

  Condition*[T] = object
    ## One `where` predicate.
    field*: string        ## field name, e.g. "name"
    op*: CompareOp
    value*: string        ## canonical text of the value (used for index lookups)
    test*: RowTest[T]     ## the predicate itself

  WhereGroup*[T] = object
    ## One `where` clause as OR of ANDs: the group matches when *one*
    ## alternative matches, and an alternative matches when *all* of its
    ## conditions match.
    ##
    ##   where(iso3 == "DEU" or iso3 == "CHE")
    ##   -> alternatives = @[@[iso3 == "DEU"], @[iso3 == "CHE"]]
    ##
    ##   where(iso3 == "DEU" or age > 60).where(name like "A%")
    ##   -> two groups (AND across `where` calls)
    alternatives*: seq[seq[Condition[T]]]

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
    groups*: seq[WhereGroup[T]]  ## all groups have to match (AND)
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

func objectHasString[T: object](x: T, value: string): bool =
  ## True when a string field or `seq[string]` field of `x` equals `value`.
  for _, f in fieldPairs(x):
    when f is string:
      if f == value: return true
    elif f is seq[string]:
      for s in f:
        if s == value: return true

func fieldContains*[T: object](fieldValue: seq[T], value: string): bool =
  ## For a sequence of objects (e.g. a `{.REF.}` list): true when any element
  ## has a string/`seq[string]` field equal to `value`.
  for x in fieldValue:
    if objectHasString(x, value): return true

func fieldIn*[T, C](fieldValue: T, values: C): bool =
  ## SQL `field IN (...)`.
  for v in values:
    when fieldValue is seq:
      if fieldContains(fieldValue, v): return true
    else:
      if fieldValue == v: return true
  false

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

func fieldPath(n: NimNode): string =
  ## The dotted path of a field expression: `city` -> "city", `home.city` ->
  ## "home.city"; "" when `n` is not a (nested) field name.
  if n.kind == nnkIdent:
    return n.strVal
  if n.kind == nnkDotExpr:
    let left = fieldPath(n[0])
    let right = fieldPath(n[1])
    if left.len > 0 and right.len > 0:
      return left & "." & right
    return ""
  ""

func accessChain(base: NimNode, path: string): NimNode =
  ## `base` with the dotted `path` applied: `row`, "home.city" -> `row.home.city`.
  result = base
  for part in path.split('.'):
    result = newDotExpr(result, ident(part))

proc unpackCond(n: NimNode): CondSpec =
  ## `field == value`, `field.startsWith(x)`, `startsWith(field, x)`,
  ## `withinRadius(field, center, km)`, `field.withinSquare(center, km)`, ...
  case n.kind
  of nnkPar:
    if n.len != 1:
      error("ydbsql: unsupported condition", n)
    unpackCond(n[0])
  of nnkInfix:
    if n[0].eqIdent("in") or n[0].eqIdent("notin"):
      # `field in [values]` (SQL `IN`) or `value in field` (Nim membership).
      # `notin` is the Nim spelling of SQL `NOT IN` (`not in` does not parse).
      let negated = n[0].eqIdent("notin")
      let leftPath = fieldPath(n[1])
      let rightPath = fieldPath(n[2])
      if leftPath.len > 0:
        return (leftPath, (if negated: coNotIn else: coIn),
                n[2], newSeq[NimNode]())
      if rightPath.len > 0:
        return (rightPath, (if negated: coNotContains else: coContains),
                n[1], newSeq[NimNode]())
      error("ydbsql: `" & n[0].strVal & "` expects a field and a value or collection", n)
    let op = case n[0].strVal
      of "==": coEq
      of "!=": coNe
      of "<": coLt
      of "<=": coLe
      of ">": coGt
      of ">=": coGe
      else: error("ydbsql: unsupported operator '" & n[0].strVal & "'", n)
    let field = fieldPath(n[1])
    if field.len == 0:
      error("ydbsql: the left hand side of a condition must be a field name", n[1])
    (field, op, n[2], newSeq[NimNode]())
  of nnkCall, nnkCommand:
    # `field like pattern` is parsed as a command call: `Command(field,
    # Command(like, pattern))`.
    if n.len == 2 and fieldPath(n[0]).len > 0 and
       n[1].kind in {nnkCall, nnkCommand} and n[1][0].eqIdent("like"):
      if n[1].len != 2:
        error("ydbsql: `like` expects a pattern", n)
      let pattern = n[1][1]
      if pattern.kind == nnkInfix and pattern[0].eqIdent("or"):
        error("ydbsql: `or` is not supported - use `and` or separate queries",
              pattern)
      return (fieldPath(n[0]), coLike, pattern, newSeq[NimNode]())

    # `field between low and high` parses as
    # Command(field, Command(between, Infix(and, low, high))).
    if n.len == 2 and fieldPath(n[0]).len > 0 and
       n[1].kind in {nnkCall, nnkCommand} and n[1].len == 2 and
       n[1][0].eqIdent("between"):
      let range = n[1][1]
      if range.kind != nnkInfix or not range[0].eqIdent("and") or
         range.len != 3:
        error("ydbsql: `between` expects `low and high`", n)
      return (fieldPath(n[0]), coBetween, range[1], @[range[2]])
    # Call and method forms: between(field, low, high), field.between(low, high)
    if n[0].kind == nnkDotExpr and n[0].len == 2 and
       n[0][1].eqIdent("between") and n.len == 3:
      let path = fieldPath(n[0][0])
      if path.len == 0:
        error("ydbsql: `between` expects a field name", n)
      return (path, coBetween, n[1], @[n[2]])
    if n[0].eqIdent("between") and n.len == 4:
      let path = fieldPath(n[1])
      if path.len == 0:
        error("ydbsql: `between` expects a field name", n[1])
      return (path, coBetween, n[2], @[n[3]])

    # Spatial predicates on a GeoPoint field:
    #   withinRadius(pos, center, km) / pos.withinRadius(center, km)
    #   withinSquare(pos, center, km) / pos.withinSquare(center, km)
    #   withinBox(pos, box)           / pos.withinBox(box)
    let spatialOps = ["withinRadius", "withinSquare", "withinBox"]
    var spatialName = ""
    var operand: NimNode = nil
    var args: seq[NimNode]
    if n[0].kind == nnkDotExpr and n[0].len == 2 and
       n[0][1].kind in {nnkIdent, nnkSym} and n[0][1].strVal in spatialOps:
      spatialName = n[0][1].strVal
      operand = n[0][0]
      for i in 1 ..< n.len: args.add n[i]
    elif n[0].kind in {nnkIdent, nnkSym} and n[0].strVal in spatialOps:
      spatialName = n[0].strVal
      if n.len < 2:
        error("ydbsql: `" & spatialName & "` expects a field", n)
      operand = n[1]
      for i in 2 ..< n.len: args.add n[i]
    if spatialName.len > 0:
      let path = fieldPath(operand)
      if path.len == 0:
        error("ydbsql: `" & spatialName & "` expects a GeoPoint field", n)
      if spatialName == "withinBox":
        if args.len != 1:
          error("ydbsql: `withinBox` expects a GeoBox", n)
        return (path, coWithinBox, args[0], newSeq[NimNode]())
      if args.len != 2:
        error("ydbsql: `" & spatialName & "` expects center and radius", n)
      let op = if spatialName == "withinRadius": coWithinRadius
               else: coWithinSquare
      return (path, op, args[0], @[args[1]])

    var opName, field, value: NimNode
    if n[0].kind == nnkDotExpr:
      (opName, field, value) = (n[0][1], n[0][0], n[1])
    elif n.len == 3:
      (opName, field, value) = (n[0], n[1], n[2])
    else:
      error("ydbsql: unsupported condition", n)
    let path = fieldPath(field)
    if path.len == 0:
      error("ydbsql: the left hand side of a condition must be a field name", field)
    let op = case opName.strVal
      of "startsWith": coStartsWith
      of "contains": coContains
      of "endsWith": coEndsWith
      of "like": coLike
      else: error("ydbsql: unsupported operator '" & opName.strVal & "'", n)
    (path, op, value, newSeq[NimNode]())
  else:
    error("ydbsql: unsupported condition", n)

proc rowTypeOf(s: NimNode): NimNode =
  ## `T` of a `Select[T]` expression.
  let t = s.getTypeInst()
  if t.kind != nnkBracketExpr or t.len != 2:
    error("ydbsql: expected a Select[T] query", s)
  t[1]

proc tupleSeqItemType(s: NimNode): NimNode =
  ## The element type of a `seq[NamedTuple]` (a `groupBy` result), or nil.
  let t = s.getTypeInst()
  if t.kind == nnkBracketExpr and t.len == 2 and
     t[0].kind in {nnkIdent, nnkSym} and t[0].strVal == "seq" and
     t[1].kind == nnkTupleTy:
    return t[1]
  nil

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
  of coIn: bindSym"coIn"
  of coNotIn: bindSym"coNotIn"
  of coNotContains: bindSym"coNotContains"
  of coBetween: bindSym"coBetween"
  of coWithinRadius: bindSym"coWithinRadius"
  of coWithinSquare: bindSym"coWithinSquare"
  of coWithinBox: bindSym"coWithinBox"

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

proc testExpression(op: CompareOp, row, value: NimNode, field: string;
                    extra: seq[NimNode] = @[]): NimNode =
  ## `row.field <op> value`, type checked by the compiler.
  ##
  ## The comparisons go through `fieldEquals` & co, so that a `seq` field is
  ## compared element wise (matching what the index stores).
  let access = accessChain(row, field)
  case op
  of coStartsWith: newCall(bindSym"fieldStartsWith", access, value)
  of coContains: newCall(bindSym"fieldContains", access, value)
  of coEndsWith: newCall(bindSym"fieldEndsWith", access, value)
  of coLike: newCall(bindSym"fieldLike", access, value)
  of coIn: newCall(bindSym"fieldIn", access, value)
  of coNotIn:
    newTree(nnkPrefix, ident"not", newCall(bindSym"fieldIn", access, value))
  of coNotContains:
    newTree(nnkPrefix, ident"not", newCall(bindSym"fieldContains", access, value))
  of coBetween:
    let lowLeg = newCall(ident">=", newCall(ident"cmp", access, value), newLit(0))
    let highLeg = newCall(ident"<=", newCall(ident"cmp", access, extra[0]),
                          newLit(0))
    newTree(nnkInfix, ident"and", lowLeg, highLeg)
  of coWithinRadius:
    newCall(bindSym"withinRadius", access, value, extra[0])
  of coWithinSquare:
    newCall(bindSym"withinSquare", access, value, extra[0])
  of coWithinBox:
    newCall(bindSym"withinBox", access, value)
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
  ## Turns the boolean chain `e` - which Nim built from `field like p and/or
  ## rest` - into `like(field, p) and/or rest`: the leftmost operand is the
  ## pattern.
  if e.kind == nnkInfix and (e[0].eqIdent("and") or e[0].eqIdent("or")):
    newTree(nnkInfix, e[0], rewrapLike(field, e[1]), e[2])
  else:
    newCall(ident"like", field, e)

proc normalizeCond(n: NimNode): NimNode =
  ## Nim parses `field like "p" and rest` as `field(like("p" and rest))`, so the
  ## conjunction ends up *inside* the pattern. Rewrite it to
  ## `like(field, "p") and rest` so `and` can be split at the top level.
  ##
  ## This is why `where(city like "%ade%" and iso3 == "DEU")` works.
  if isLikeCommand(n) and n[1][1].kind == nnkInfix and
     (n[1][1][0].eqIdent("and") or n[1][1][0].eqIdent("or")):
    rewrapLike(n[0], n[1][1])
  else:
    n

proc fixNamedEq(n: NimNode): NimNode =
  ## `where(q, iso3 = "CHE")` looks like SQL, but Nim parses `a = b` as a named
  ## argument (`ExprEqExpr`, and `(a = b)` as an assignment). Rewrite it to
  ## `==`, which is what a SQL author means:
  ##
  ##   `field = value`          -> `field == value`
  ##   `a or b or field = value`-> `a or b or field == value`
  ##
  ## Nim only accepts `=` in a few positions (`where(city = "x")`, at the end of
  ## an `and`/`or` chain, inside parentheses); elsewhere it is a parse error, so
  ## `==` remains the safe spelling.
  if n.kind notin {nnkExprEqExpr, nnkAsgn}:
    return n
  let lhs = n[0]
  let value = n[1]
  proc eqOf(tail: NimNode): NimNode =
    if tail.kind == nnkIdent:
      newTree(nnkInfix, ident"==", tail, value)
    elif tail.kind == nnkInfix and
         (tail[0].eqIdent("and") or tail[0].eqIdent("or")):
      newTree(nnkInfix, tail[0], tail[1], eqOf(tail[2]))
    else:
      error("ydbsql: `=` is not an equality in Nim - use `==`", n)
  eqOf(lhs)

proc toDnf(n: NimNode): seq[seq[NimNode]] =
  ## Rewrites a boolean condition into disjunctive normal form: a list of
  ## alternatives (OR), each a list of conditions (AND).
  ##
  ## `field like "p"` is a command call, so Nim parses `field like "p" and rest`
  ## as `field(like("p" and rest))` - `normalizeCond` repairs that first.
  let m = normalizeCond(fixNamedEq(n))
  if m.kind == nnkPar and m.len == 1:
    result = toDnf(m[0])
  elif m.kind == nnkInfix and m[0].eqIdent("and"):
    for a in toDnf(m[1]):
      for b in toDnf(m[2]):
        result.add a & b
  elif m.kind == nnkInfix and m[0].eqIdent("or"):
    result = toDnf(m[1])
    result.add toDnf(m[2])
  else:
    result.add @[m]

proc conditionStmt(T, altSym: NimNode, c: CondSpec): NimNode =
  ## `block: let v = valueExpr; alt.add Condition[T](...)` - one predicate.
  let fieldLit = newLit(c.field)
  let opNode = opIdent(c.op)
  let valueSym = genSym(nskLet, "queryValue")
  var extraSyms: seq[NimNode]
  var bindings = newStmtList()
  let valueExprNode = c.value
  bindings.add quote do:
    let `valueSym` = `valueExprNode`
  for i, e in c.extra:
    let extraSym = genSym(nskLet, "queryArg" & $i)
    extraSyms.add extraSym
    let extraExprNode = e
    bindings.add quote do:
      let `extraSym` = `extraExprNode`
  let test = testLambda(T, testExpression(c.op, ident"row", valueSym,
                                          c.field, extraSyms))
  let valueExpr =
    if c.op in {coWithinRadius, coWithinSquare, coWithinBox, coIn, coNotIn,
                coBetween}:
      newLit("")
    else: newCall(bindSym"conditionValue", opNode, valueSym)
  result = quote do:
    block:
      `bindings`
      `altSym`.add Condition[`T`](
        field: `fieldLit`,
        op: `opNode`,
        value: `valueExpr`,
        test: `test`)

proc groupStmt(T: NimNode; alts: seq[seq[CondSpec]]): NimNode =
  ## Code that builds a `WhereGroup[T]` from the DNF of one `where` call.
  let groupSym = genSym(nskVar, "group")
  var body = newStmtList()
  for alt in alts:
    let altSym = genSym(nskVar, "alt")
    var conds = newStmtList()
    for c in alt:
      conds.add conditionStmt(T, altSym, c)
    body.add quote do:
      block:
        var `altSym`: seq[Condition[`T`]]
        `conds`
        `groupSym`.alternatives.add `altSym`
  result = quote do:
    block:
      var `groupSym`: WhereGroup[`T`]
      `body`
      `groupSym`

func rowMatches*[T](group: WhereGroup[T], row: T): bool =
  ## `true` when `row` matches one of the group's OR alternatives.
  for alt in group.alternatives:
    var ok = true
    for cond in alt:
      if not cond.test(row):
        ok = false
        break
    if ok: return true
  false

proc conditionAlts(conds: NimNode, s: NimNode, op: string):
    seq[seq[CondSpec]] =
  ## Parses the conditions of a `where` / `having` call into DNF.
  if conds.len == 0:
    error("ydbsql: `" & op & "` expects a condition", s)

  # all arguments of one call are AND-ed
  var andNode: NimNode = nil
  for c in conds:
    let one = fixNamedEq(c)
    andNode = if andNode.isNil: one
              else: newTree(nnkInfix, ident"and", andNode, one)
  if andNode.isNil:
    error("ydbsql: `" & op & "` expects a condition", s)
  for alt in toDnf(andNode):
    var one: seq[CondSpec]
    for part in alt:
      one.add unpackCond(part)
    result.add one

macro where*(s: typed, conds: varargs[untyped]): untyped =
  ## Adds predicates to a query, e.g.
  ## `where(q, age > 30 and (name == "Bob" or name == "Eve"))`.
  ##
  ## Conditions of one call are OR-ed / AND-ed as written, calls are AND-ed.
  let T = rowTypeOf(s)
  let alts = conditionAlts(conds, s, "where")
  let resSym = genSym(nskVar, "res")
  let group = groupStmt(T, alts)
  result = quote do:
    block:
      var `resSym` = `s`
      `resSym`.groups.add `group`
      `resSym`

macro having*(s: typed, conds: varargs[untyped]): untyped =
  ## Filters the result of a `groupBy`, like SQL `HAVING`:
  ## `select(City).groupBy(city, cnt = count()).having(cnt > 1)`.
  ##
  ## Conditions see the group keys and aggregate aliases of the result rows;
  ## the same boolean rules as `where` apply (`and`/`or`, chained calls
  ## are AND-ed).
  let elem = tupleSeqItemType(s)
  if elem.isNil:
    error("ydbsql: `having` expects a groupBy result", s)
  let alts = conditionAlts(conds, s, "having")
  let resSym = genSym(nskVar, "res")
  let group = groupStmt(elem, alts)
  let groupSym = genSym(nskLet, "group")
  let rowSym = genSym(nskForVar, "row")
  let seqTy = newTree(nnkBracketExpr, bindSym"seq", elem)
  let matchesSym = bindSym"rowMatches"
  result = quote do:
    block:
      let `groupSym` = `group`
      var `resSym`: `seqTy`
      for `rowSym` in `s`:
        if `matchesSym`(`groupSym`, `rowSym`):
          `resSym`.add `rowSym`
      `resSym`

proc buildOrderBy(s, field: NimNode, descending: bool): NimNode =
  let T = rowTypeOf(s)
  let name = fieldPath(field)
  if name.len == 0:
    error("ydbsql: `orderBy` expects a field name", field)
  let (lhs, rhs) =
    if descending: (accessChain(ident"b", name), accessChain(ident"a", name))
    else: (accessChain(ident"a", name), accessChain(ident"b", name))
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

func indexCondition(alt: seq[Condition], indexed: seq[string]): int =
  ## The position of the first condition of `alt` that an index can serve,
  ## `-1` when the alternative has to be checked by loading records.
  for i, c in alt:
    if hasUsableIndex(c, indexed): return i
  -1

func matches*[T](g: WhereGroup[T], row: T): bool =
  ## True when one of the alternatives matches `row`.
  for alt in g.alternatives:
    var ok = true
    for c in alt:
      if not c.test(row):
        ok = false
        break
    if ok: return true

func indexPlan[T](s: Select[T], indexed: seq[string]): int =
  ## The group whose candidates can all be produced from index hits.
  ##
  ## Only used when *every* alternative of the group has an indexable
  ## condition - otherwise the index hits would not cover the group and the
  ## table has to be scanned.
  for gi, g in s.groups:
    if g.alternatives.len == 0: continue
    var usable = true
    for alt in g.alternatives:
      if indexCondition(alt, indexed) < 0:
        usable = false
        break
    if usable: return gi
  -1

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

  iterator candidates(): seq[string] =
    ## The record keys the query has to look at.
    ##
    ## This is a separate iterator so that `records` itself has a *single*
    ## `yield`: an inline iterator with several yield sites is inlined into the
    ## loop body of its caller more than once, which breaks closures that the
    ## caller creates in that body (Nim 2.4).
    if orderPos >= 0:
      let ob = s.order[orderPos]
      var seen: HashSet[string]
      for (_, subs) in indexAll[T](ob.field, s.globalName, ob.descending):
        # a seq field has one entry per value: keep the first (= lowest) one
        if not seen.containsOrIncl(signature(subs)):
          yield subs
    else:
      let plan = indexPlan(s, indexed)
      if plan >= 0:
        # every alternative of this group starts from an index hit, so the
        # union of the hits is a superset of the matching records
        var seen: HashSet[string]
        for alt in s.groups[plan].alternatives:
          let c = alt[indexCondition(alt, indexed)]
          if c.op == coEq:
            for subs in indexRecords[T](c.field, c.value, s.globalName):
              if not seen.containsOrIncl(signature(subs)):
                yield subs
          else:
            for subs in indexRecordsPrefix[T](c.field, c.value, s.globalName):
              if not seen.containsOrIncl(signature(subs)):
                yield subs
      else:
        for key in recordKeys(s.globalName, s.prefix, s.keyDepth):
          yield key

  var skip = s.offsetV
  var emitted = 0
  for subs in candidates():
    # index hits have to honour the scan prefix as well
    var inPrefix = true
    for i in 0 ..< s.prefix.len:
      if i >= subs.len or subs[i] != s.prefix[i]:
        inPrefix = false
        break
    if inPrefix:
      let row = tryLoadObject[T](subs, s.globalName)
      if row.isSome:
        var ok = true
        for g in s.groups:
          if not g.matches(row.get()):
            ok = false
            break
        if ok:
          if skip > 0:
            dec skip
          else:
            yield (subs, row.get())
            inc emitted
            if s.limitV >= 0 and emitted >= s.limitV:
              break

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
# Joins
#-----------------------------

type
  JoinKey*[T] = proc (row: T): string {.closure.}

  Join*[L, R] = object
    ## Two tables related by one field each:
    ##
    ## .. code-block:: nim
    ##   for (u, o) in select(User).join(Order, id == user_id):
    ##     echo u.name, " buys ", o.item
    ##
    ## Every left row is paired with the right rows whose join field holds the
    ## same value. The right side is queried once per left row, so an
    ## `{.INDEX.}` on the right join field turns the join into one index hit
    ## per left row instead of a scan (without an index the right table is
    ## filtered for every left row).
    ##
    ## `where`, `keyDepth`, `prefix`, `orderBy`, `limit` and `offset` of the
    ## left side apply to the left rows; the right side is used as a relation,
    ## so its `where`/`prefix` filter the matches and its `orderBy` sorts them
    ## per left row. Its `limit`/`offset` are ignored.
    left*: Select[L]
    right*: Select[R]
    leftField*: string    ## the join field of a left row, e.g. "id"
    rightField*: string   ## the join field of a right row, e.g. "user_id"
    leftKey*: JoinKey[L]  ## canonical text of `leftField`, as the index keeps it
    rightKey*: JoinKey[R]
    leftIsRef*: bool      ## `leftField` is a single `{.REF.}` field
    rightIsRef*: bool     ## `rightField` is a single `{.REF.}` field
    rightIsId*: bool      ## `rightField` is the single `{.ID.}` field / key

  LeftJoin*[L, R] = object
    ## A left outer join, the result of `leftJoin`: every left row paired with
    ## each of its matches and with `none` when it has none.
    ##
    ## .. code-block:: nim
    ##   for (u, o) in select(User).leftJoin(Order, id == user_id):
    ##     if o.isSome: echo u.name, " buys ", o.get().item
    ##     else: echo u.name, " has no orders"
    join*: Join[L, R]

  RightJoin*[L, R] = object
    ## A right outer join, the result of `rightJoin`: every right row paired
    ## with each of its matches and with `none` when no left row matches.
    ##
    ## .. code-block:: nim
    ##   for (u, o) in select(User).rightJoin(Order, id == user_id):
    ##     if u.isSome: echo u.get().name, " buys ", o.item
    ##     else: echo "unknown customer buys ", o.item
    join*: Join[L, R]

  FullJoin*[L, R] = object
    ## A full outer join, the result of `fullJoin`: every pair that matches,
    ## plus every left row and every right row that found no match.
    ##
    ## .. code-block:: nim
    ##   for (u, o) in select(User).fullJoin(Order, id == user_id):
    ##     if u.isSome and o.isSome: echo u.get().name, " buys ", o.get().item
    ##     elif u.isSome: echo u.get().name, " has no orders"
    ##     else: echo "unknown customer buys ", o.get().item
    join*: Join[L, R]

proc sortRows[T](rows: var seq[T], specs: seq[OrderBy[T]]) =
  ## Sorts `rows` by the order keys of a query (`records` only returns index
  ## order, so a join sorts the matches itself).
  if specs.len == 0 or rows.len < 2: return
  rows.sort(proc (a, b: T): int =
    for ob in specs:
      result = ob.cmp(a, b)
      if result != 0: return)

proc refStoredId[T](row: T, field, ownerGlobal: string): string =
  ## The id stored for a `{.REF.}` field in the owner's record. Lets a join
  ## compare the reference by its id without resolving the referenced object.
  let gbl = if ownerGlobal.startsWith("^"): ownerGlobal else: "^" & ownerGlobal
  var key = initYdbKey(gbl)
  var idFields = 0
  for _, value in fieldPairs(row):
    when value.hasCustomPragma(ID):
      inc idFields
      key.addSub indexValueOf(value)
  if idFields == 0:
    raise newException(YdbError,
      "ydbsql: joining on a {.REF.} field needs {.ID.} fields on the owner type")
  key.addSub field
  ydb_get(key)

proc leftJoinKey[L, R](j: Join[L, R], row: L): string =
  if j.leftIsRef:
    refStoredId(row, j.leftField, j.left.globalName)
  else:
    j.leftKey(row)

proc rightJoinKey[L, R](j: Join[L, R], row: R): string =
  if j.rightIsRef:
    refStoredId(row, j.rightField, j.right.globalName)
  else:
    j.rightKey(row)

iterator matchesOf[L: object, R: object](j: Join[L, R], leftRow: L): R =
  ## The right rows that belong to one left row.
  let key = leftJoinKey(j, leftRow)
  var found: seq[R]
  if j.rightIsId and j.right.keyDepth == 1 and j.right.prefix.len == 0:
    # the join field is the right record key: one direct lookup instead of a scan
    let candidate = tryLoadObject[R](@[key], j.right.globalName)
    if candidate.isSome:
      var rightRow = candidate.get()
      var ok = true
      for g in j.right.groups:
        if not g.matches(rightRow):
          ok = false
          break
      if ok: found.add rightRow
  else:
    # ask the right side for `rightField == key`: this is an index lookup when
    # the field has an index and a filtered scan otherwise
    var q = j.right
    q.limitV = NoLimit
    q.offsetV = 0
    q.order.setLen(0)                # applied per left row, see below
    q.groups.add WhereGroup[R](alternatives: @[@[
      Condition[R](field: j.rightField, op: coEq, value: key,
                   test: proc (rightRow: R): bool =
                     rightJoinKey(j, rightRow) == key)]])
    for (_, rightRow) in q.records:
      found.add rightRow
  sortRows(found, j.right.order)
  for rightRow in found:
    yield rightRow

iterator items*[L: object, R: object](j: Join[L, R]): (L, R) =
  ## Every matching `(left, right)` pair, left row major.
  for (_, leftRow) in j.left.records:
    for rightRow in j.matchesOf(leftRow):
      yield (leftRow, rightRow)

iterator items*[L: object, R: object](j: LeftJoin[L, R]): (L, Option[R]) =
  ## Every left row with one of its matches - or with `none` when it has none.
  for (_, leftRow) in j.join.left.records:
    var found: seq[Option[R]]
    for rightRow in j.join.matchesOf(leftRow):
      found.add some(rightRow)
    if found.len == 0:
      found.add default(Option[R])
    for rightRow in found:
      yield (leftRow, rightRow)

iterator items*[L: object, R: object](j: RightJoin[L, R]): (Option[L], R) =
  ## Every right row with one of its matches - or with `none` when no left row
  ## matches.
  # the left matches are collected per join key first, so the left side is
  # traversed once instead of once per right row
  var buckets: Table[string, seq[L]]
  for (_, leftRow) in j.join.left.records:
    buckets.mgetOrPut(leftJoinKey(j.join, leftRow), @[]).add leftRow
  var rights: seq[R]
  for (_, rightRow) in j.join.right.records:
    rights.add rightRow
  sortRows(rights, j.join.right.order)
  for rightRow in rights:
    var found: seq[Option[L]]
    let key = rightJoinKey(j.join, rightRow)
    if buckets.hasKey(key):
      var lefts = buckets[key]
      sortRows(lefts, j.join.left.order)
      for leftRow in lefts:
        found.add some(leftRow)
    if found.len == 0:
      found.add default(Option[L])
    for leftRow in found:
      yield (leftRow, rightRow)

iterator fullRows[L: object, R: object](j: FullJoin[L, R]):
    (Option[L], Option[R]) =
  ## The rows of a full join: the left side first (with its matches or with
  ## `none`), then the right rows no left row matched.
  var leftKeys: HashSet[string]
  var extras: seq[R]
  for (_, leftRow) in j.join.left.records:
    let key = leftJoinKey(j.join, leftRow)
    leftKeys.incl key
    var found: seq[R]
    for rightRow in j.join.matchesOf(leftRow):
      found.add rightRow
    sortRows(found, j.join.right.order)
    if found.len == 0:
      yield (some(leftRow), default(Option[R]))
    else:
      for rightRow in found:
        yield (some(leftRow), some(rightRow))
  for (_, rightRow) in j.join.right.records:
    if not leftKeys.contains(rightJoinKey(j.join, rightRow)):
      extras.add rightRow
  sortRows(extras, j.join.right.order)
  for rightRow in extras:
    yield (default(Option[L]), some(rightRow))

iterator items*[L: object, R: object](j: FullJoin[L, R]):
    (Option[L], Option[R]) =
  ## Every matched pair as `(some(left), some(right))`, every left row without a
  ## match as `(some(left), none)` and every right row without a match as
  ## `(none, some(right))`.
  for row in j.fullRows:
    yield row

proc all*[L: object, R: object](j: Join[L, R]): seq[(L, R)] =
  ## Every matching pair as `(left, right)`.
  for pair in j.items:
    result.add pair

proc count*[L: object, R: object](j: Join[L, R]): int =
  ## The number of matching pairs (no result seq is built).
  for pair in j.items:
    inc result

proc first*[L: object, R: object](j: Join[L, R]): Option[(L, R)] =
  ## The first matching pair, `none` when the join is empty.
  for pair in j.items:
    return some(pair)
  default(Option[(L, R)])

proc all*[L: object, R: object](j: LeftJoin[L, R]): seq[(L, Option[R])] =
  ## Every row of the left join as `(left, some(right))` or `(left, none)`.
  for pair in j.items:
    result.add pair

proc count*[L: object, R: object](j: LeftJoin[L, R]): int =
  ## The number of result rows - a left row without a match counts once.
  for pair in j.items:
    inc result

proc first*[L: object, R: object](j: LeftJoin[L, R]): Option[(L, Option[R])] =
  ## The first row of the left join, `none` when the left side is empty.
  for pair in j.items:
    return some(pair)
  default(Option[(L, Option[R])])

proc all*[L: object, R: object](j: RightJoin[L, R]): seq[(Option[L], R)] =
  ## Every row of the right join as `(some(left), right)` or `(none, right)`.
  for pair in j.items:
    result.add pair

proc count*[L: object, R: object](j: RightJoin[L, R]): int =
  ## The number of result rows - a right row without a match counts once.
  for pair in j.items:
    inc result

proc first*[L: object, R: object](j: RightJoin[L, R]): Option[(Option[L], R)] =
  ## The first row of the right join, `none` when the right side is empty.
  for pair in j.items:
    return some(pair)
  default(Option[(Option[L], R)])

proc all*[L: object, R: object](j: FullJoin[L, R]):
    seq[(Option[L], Option[R])] =
  ## Every row of the full join.
  for pair in j.items:
    result.add pair

proc count*[L: object, R: object](j: FullJoin[L, R]): int =
  ## The number of result rows - an unmatched row of either side counts once.
  for pair in j.items:
    inc result

proc first*[L: object, R: object](j: FullJoin[L, R]):
    Option[(Option[L], Option[R])] =
  ## The first row of the full join, `none` when both sides are empty.
  for pair in j.items:
    return some(pair)
  default(Option[(Option[L], Option[R])])

# ---- compile time side of `join` ---------------------------------------

proc objectFieldNames(T: NimNode): seq[string] =
  ## The field names of an object type, evaluated at compile time.
  var impl = T.getTypeImpl()
  if impl.kind == nnkRefTy:
    impl = impl[0]
  if impl.kind != nnkObjectTy or impl[2].kind != nnkRecList:
    return @[]
  for field in impl[2]:
    if field.kind == nnkIdentDefs:
      for i in 0 ..< field.len - 2:      # the last child is the default value
        result.add field[i].strVal

proc objectRecList(T: NimNode): NimNode =
  ## Field list of an object type with pragmas intact, evaluated at compile
  ## time (`getTypeImpl` strips custom pragmas).
  var impl = T
  if impl.kind in {nnkSym, nnkIdent}:
    impl = impl.getImpl()
  if impl.kind == nnkTypeDef:
    impl = impl[2]
  if impl.kind == nnkRefTy:
    impl = impl[0]
  if impl.kind == nnkObjectTy and impl.len > 2 and impl[2].kind == nnkRecList:
    return impl[2]
  nil

proc ideNameOf(n: NimNode): string =
  case n.kind
  of nnkPragmaExpr: ideNameOf(n[0])
  of nnkIdent, nnkSym: n.strVal
  else: ""

proc fieldPragmas(T: NimNode, fieldName: string): NimNode =
  let rec = objectRecList(T)
  if rec.isNil: return nil
  for field in rec:
    if field.kind != nnkIdentDefs: continue
    for i in 0 ..< field.len - 2:
      let n = field[i]
      if ideNameOf(n) == fieldName:
        if n.kind == nnkPragmaExpr: return n[1]
        return nil
  nil

proc fieldHasPragma(T: NimNode, fieldName, pragmaName: string): bool =
  let pragmas = fieldPragmas(T, fieldName)
  if pragmas.isNil: return false
  for p in pragmas:
    if p.eqIdent(pragmaName): return true
  false

proc fieldTypeOf(T: NimNode, fieldName: string): NimNode =
  let rec = objectRecList(T)
  if rec.isNil: return nil
  for field in rec:
    if field.kind != nnkIdentDefs: continue
    for i in 0 ..< field.len - 2:
      if ideNameOf(field[i]) == fieldName:
        return field[^2]
  nil

proc fieldIsSeq(T: NimNode, fieldName: string): bool =
  let typ = fieldTypeOf(T, fieldName)
  not typ.isNil and typ.kind == nnkBracketExpr and typ.len == 2 and
    typ[0].kind in {nnkIdent, nnkSym} and typ[0].strVal == "seq"

proc objectIdFields(T: NimNode): seq[string] =
  let rec = objectRecList(T)
  if rec.isNil: return @[]
  for field in rec:
    if field.kind != nnkIdentDefs: continue
    for i in 0 ..< field.len - 2:
      let n = field[i]
      if n.kind == nnkPragmaExpr:
        for p in n[1]:
          if p.eqIdent("ID"):
            result.add ideNameOf(n)
            break

proc joinSideType(n: NimNode, argName: string): NimNode =
  ## The row type of a `select(T)` query or of a type (`T`).
  let t = n.getTypeInst()
  if t.kind == nnkBracketExpr and t.len == 2 and
     t[0].strVal in ["Select", "typeDesc"]:
    return t[1]
  error("ydbsql: `join` expects a `select(" & argName & ")` query or a type",
        n)

proc isSelectQuery(n: NimNode): bool =
  let t = n.getTypeInst()
  t.kind == nnkBracketExpr and t.len == 2 and t[0].strVal == "Select"

type
  JoinOperand = tuple[field: string, left: bool]

proc addJoinCandidate(cands: var seq[JoinOperand], field: string, left: bool) =
  for c in cands:
    if c.field == field and c.left == left: return
  cands.add (field, left)

proc topPathSegment(path: string): string =
  let dot = path.find('.')
  if dot < 0: path else: path[0 ..< dot]

proc joinOperandCandidates(n: NimNode, leftName, rightName: string,
                           leftFields, rightFields: seq[string]):
    seq[JoinOperand] =
  ## Possible `(field, side)` interpretations of one join operand. Supports
  ## plain fields, type-qualified fields (`City.id`), nested paths
  ## (`home.city`) and arbitrary row aliases from the enclosing loop
  ## (`c.poi == p.id`).
  let path = fieldPath(n)
  if path.len == 0:
    error("ydbsql: `join` expects `leftField == rightField`, got " &
          n.repr, n)
  let dot = path.find('.')
  if dot < 0:
    if path in leftFields: addJoinCandidate(result, path, true)
    if path in rightFields: addJoinCandidate(result, path, false)
    return result
  let head = path[0 ..< dot]
  let rest = path[dot + 1 .. ^1]
  if cmpIgnoreCase(head, leftName) == 0:
    addJoinCandidate(result, rest, true)
    return result
  if cmpIgnoreCase(head, rightName) == 0:
    addJoinCandidate(result, rest, false)
    return result
  if head in leftFields or head in rightFields:
    # nested field path, e.g. `home.city`
    if head in leftFields: addJoinCandidate(result, path, true)
    if head in rightFields: addJoinCandidate(result, path, false)
    return result
  # the head is a row alias rather than a field or type name: use the field
  # after the alias (`c.poi` -> `poi`)
  let top = topPathSegment(rest)
  if top in leftFields: addJoinCandidate(result, rest, true)
  if top in rightFields: addJoinCandidate(result, rest, false)
  result

proc resolveJoinOperands(a, b: NimNode, leftName, rightName: string,
                         leftFields, rightFields: seq[string]):
    tuple[leftField: string, rightField: string] =
  let aCands = joinOperandCandidates(a, leftName, rightName,
                                     leftFields, rightFields)
  if aCands.len == 0:
    error("ydbsql: '" & fieldPath(a) & "' is neither a field of " & leftName &
          " nor of " & rightName, a)
  let bCands = joinOperandCandidates(b, leftName, rightName,
                                     leftFields, rightFields)
  if bCands.len == 0:
    error("ydbsql: '" & fieldPath(b) & "' is neither a field of " & leftName &
          " nor of " & rightName, b)

  var matches: seq[tuple[leftField: string, rightField: string]] = @[]
  for ac in aCands:
    for bc in bCands:
      if ac.left == bc.left: continue
      let lf = if ac.left: ac.field else: bc.field
      let rf = if bc.left: ac.field else: bc.field
      var seen = false
      for m in matches:
        if m.leftField == lf and m.rightField == rf:
          seen = true
          break
      if not seen: matches.add (lf, rf)
  if matches.len == 0:
    error("ydbsql: a join needs one field of " & leftName & " and one field of " &
          rightName, a)
  if matches.len > 1:
    error("ydbsql: ambiguous join fields '" & fieldPath(a) & "' and '" &
          fieldPath(b) & "' - qualify them with " & leftName & ". or " &
          rightName & ".", a)
  matches[0]

proc joinKeyLambda(T: NimNode, path: string): NimNode =
  ## AST of `proc (row: T): string` - the canonical join key of a row.
  lambdaOf(ident"string", [newIdentDefs(ident"row", T)],
           newStmtList(newCall(bindSym"indexValueOf",
                               accessChain(ident"row", path))))

type
  JoinKind = enum
    jkInner, jkLeft, jkRight, jkFull

proc buildJoin(s, inner, on: NimNode, kind: JoinKind): NimNode =
  ## The AST of a `join`, `leftJoin`, `rightJoin` or `fullJoin`.
  ##
  ## Either side may be a type (the whole table) or a `select` query, which
  ## carries filters, ordering and paging. The condition names one field of the
  ## left row and one field of the right row - in either order; when the names
  ## are ambiguous they can be qualified with the type name
  ## (`User.id == Order.user_id`). Nested paths (`home.city`) work as long as
  ## the outermost name is unique.
  let leftArg = joinSideType(s, "left")
  let rightArg = joinSideType(inner, "right")
  let leftName = leftArg.strVal
  let rightName = rightArg.strVal

  if on.kind != nnkInfix or on[0].strVal notin ["==", "="]:
    error("ydbsql: `join` expects a condition `leftField == rightField`", on)

  let leftFields = objectFieldNames(leftArg)
  let rightFields = objectFieldNames(rightArg)
  if leftFields.len == 0 or rightFields.len == 0:
    error("ydbsql: `join` works on object types", on)

  let (leftField, rightField) = resolveJoinOperands(
    on[1], on[2], leftName, rightName, leftFields, rightFields)

  let leftIsRef = not leftField.contains('.') and
                  fieldHasPragma(leftArg, leftField, "REF") and
                  not fieldIsSeq(leftArg, leftField)
  let rightIsRef = not rightField.contains('.') and
                   fieldHasPragma(rightArg, rightField, "REF") and
                   not fieldIsSeq(rightArg, rightField)
  let rightIdFields = objectIdFields(rightArg)
  let rightIsId = not rightField.contains('.') and
                  rightIdFields.len == 1 and rightIdFields[0] == rightField and
                  not fieldIsSeq(rightArg, rightField)

  let leftLit = newLit(leftField)
  let rightLit = newLit(rightField)
  let leftRefLit = newLit(leftIsRef)
  let rightRefLit = newLit(rightIsRef)
  let rightIdLit = newLit(rightIsId)
  let leftKey = joinKeyLambda(leftArg, leftField)
  let rightKey = joinKeyLambda(rightArg, rightField)
  let leftExpr = if isSelectQuery(s): s else: newCall(ident"select", s)
  let rightExpr = if isSelectQuery(inner): inner else: newCall(ident"select", inner)
  let innerJoin = quote do:
    Join[`leftArg`, `rightArg`](left: `leftExpr`,
                                right: `rightExpr`,
                                leftField: `leftLit`,
                                rightField: `rightLit`,
                                leftKey: `leftKey`,
                                rightKey: `rightKey`,
                                leftIsRef: `leftRefLit`,
                                rightIsRef: `rightRefLit`,
                                rightIsId: `rightIdLit`)
  case kind
  of jkInner:
    result = innerJoin
  of jkLeft:
    result = quote do:
      LeftJoin[`leftArg`, `rightArg`](join: `innerJoin`)
  of jkRight:
    result = quote do:
      RightJoin[`leftArg`, `rightArg`](join: `innerJoin`)
  of jkFull:
    result = quote do:
      FullJoin[`leftArg`, `rightArg`](join: `innerJoin`)

macro join*(s: typed, inner: typed, on: untyped): untyped =
  ## Joins two tables on one field each and yields only the pairs that match
  ## (the SQL `INNER JOIN`):
  ##
  ## .. code-block:: nim
  ##   for (u, o) in select(User).join(Order, id == user_id):
  ##     echo u.name, " buys ", o.item
  ##
  ##   for (u, o) in join(User, select(Order).where(item like "HDD%"), on = id == user_id):
  ##     echo u.name, " buys ", o.item
  ##
  ## Either side may be a type (the whole table) or a `select` query, which
  ## carries filters, ordering and paging. The condition names one field of the
  ## left row and one field of the right row - in either order; when the names
  ## are ambiguous they can be qualified with the type name
  ## (`User.id == Order.user_id`). Nested paths (`home.city`) work as long as
  ## the outermost name is unique. See `leftJoin` for the outer join.
  buildJoin(s, inner, on, jkInner)

macro leftJoin*(s: typed, inner: typed, on: untyped): untyped =
  ## Joins two tables and keeps *every* left row (the SQL `LEFT JOIN`): a left
  ## row without a match is yielded once with `none`.
  ##
  ## .. code-block:: nim
  ##   for (u, o) in select(User).leftJoin(Order, id == user_id):
  ##     if o.isSome: echo u.name, " buys ", o.get().item
  ##     else: echo u.name, " has no orders"
  ##
  ## The arguments are the ones of `join`; the result is `(left, Option[right])`
  ## and `all`, `count` and `first` are available as for a query.
  buildJoin(s, inner, on, jkLeft)

macro rightJoin*(s: typed, inner: typed, on: untyped): untyped =
  ## Joins two tables and keeps *every* right row (the SQL `RIGHT JOIN`): a right
  ## row without a match is yielded once with `none` on the left.
  ##
  ## .. code-block:: nim
  ##   for (u, o) in select(User).rightJoin(Order, id == user_id):
  ##     if u.isSome: echo u.get().name, " buys ", o.item
  ##     else: echo "unknown customer buys ", o.item
  ##
  ## The arguments are the ones of `join`; the result is
  ## `(Option[left], right)`. The left side is read once into a key -> rows
  ## table, so a right join costs one pass over each side.
  buildJoin(s, inner, on, jkRight)

macro fullJoin*(s: typed, inner: typed, on: untyped): untyped =
  ## Joins two tables and keeps the rows of *both* sides (the SQL
  ## `FULL OUTER JOIN`): every match comes back as
  ## `(some(left), some(right))`, a left row without a match as
  ## `(some(left), none)` and a right row without a match as
  ## `(none, some(right))`.
  ##
  ## .. code-block:: nim
  ##   for (u, o) in select(User).fullJoin(Order, id == user_id):
  ##     if u.isSome and o.isSome: echo u.get().name, " buys ", o.get().item
  ##     elif u.isSome: echo u.get().name, " has no orders"
  ##     else: echo "unknown customer buys ", o.get().item
  ##
  ## The arguments are the ones of `join`. The left side is traversed once, the
  ## right side once more to find the rows no left row matched, so a full join
  ## costs one index lookup (or scan) per left row plus one pass over the right
  ## side.
  buildJoin(s, inner, on, jkFull)

#-----------------------------
# Grouping / aggregation
#-----------------------------

type
  AggKind = enum aggSum, aggCount, aggMin, aggMax, aggAvg

  AggSpec = object
    kind: AggKind
    field: string     ## aggregated field ("" for `count()`)
    alias: string     ## field name in the result row

proc aggKind(name: string): AggKind =
  case name
  of "sum": aggSum
  of "count": aggCount
  of "min": aggMin
  of "max": aggMax
  of "avg", "mean": aggAvg
  else:
    raise newException(ValueError,
                       "ydbsql: unsupported aggregate '" & name & "'")

macro groupBy*(s: typed, specs: varargs[untyped]): untyped =
  ## Groups the matching records and aggregates them, e.g.
  ##
  ## .. code-block:: nim
  ##   for r in select(City, keyDepth = 2).groupBy(iso3, sum(population)):
  ##     echo r.iso3, " ", r.population          # population = total per country
  ##
  ##   for r in select(Person).groupBy(city, n = count(), avgAge = avg(age)):
  ##     echo r.city, " ", r.n, " ", r.avgAge
  ##
  ## Plain field names are the group keys, `sum`, `min`, `max`, `avg`/`mean` and
  ## `count()` the aggregates. An aggregate is named after its field unless a
  ## name is given (`total = sum(population)`). Without an aggregate the query
  ## returns the distinct key values (`SELECT DISTINCT`).
  ##
  ## The result is a `seq` of named tuples, sorted by the group keys. The rows
  ## are the ones the query selects, so `where`, `orderBy`, `limit` and
  ## `offset` apply to the input of the aggregation. A `having` call on the
  ## result filters the aggregated rows by their group keys and aliases
  ## (`groupBy(city, cnt = count()).having(cnt > 1)`).
  let T = rowTypeOf(s)

  var keys: seq[string]
  var aggs: seq[AggSpec]
  for spec in specs:
    var n = spec
    var alias = ""
    if n.kind in {nnkExprEqExpr, nnkAsgn}:      # `total = sum(population)`
      if n[0].kind != nnkIdent:
        error("ydbsql: an aggregate alias must be a name", n[0])
      alias = n[0].strVal
      n = n[1]
    if n.kind == nnkIdent:
      keys.add n.strVal
    elif n.kind == nnkCall and n[0].kind == nnkIdent:
      let kind = try: aggKind(n[0].strVal)
                 except ValueError as e: error(e.msg)
      var field = ""
      if n.len == 2:
        if n[1].kind != nnkIdent:
          error("ydbsql: an aggregate takes a field name", n[1])
        field = n[1].strVal
      elif n.len != 1:
        error("ydbsql: an aggregate takes a field name", n)
      if field.len == 0 and kind != aggCount:
        error("ydbsql: '" & n[0].strVal & "' needs a field", n)
      var name = alias
      if name.len == 0:
        name = if kind == aggCount and field.len == 0: "count" else: field
      aggs.add AggSpec(kind: kind, field: field, alias: name)
    elif fieldPath(n).len > 0:
      error("ydbsql: groupBy groups by top level fields; '" & fieldPath(n) &
            "' is nested", n)
    else:
      error("ydbsql: groupBy expects field names and aggregates", n)

  if keys.len == 0:
    error("ydbsql: groupBy needs at least one field to group by", s)

  # ---- type expressions: typeof(sample.field), int, float -----------------
  # `T` comes from `getTypeInst`, so it can only be used in type positions -
  # a default value of it gives us the field types (`typeof(sample.field)`).
  let sampleSym = genSym(nskVar, "sample")
  let itemSym = genSym(nskForVar, "item")
  let recSym = genSym(nskLet, "rec")
  let idxSym = genSym(nskForVar, "i")
  proc fieldType(field: string): NimNode =
    newCall(ident"typeof", newDotExpr(sampleSym, ident(field)))

  let keyTy = newNimNode(nnkTupleTy)
  let rowTy = newNimNode(nnkTupleTy)
  for k in keys:
    keyTy.add newIdentDefs(ident(k), fieldType(k))
    rowTy.add newIdentDefs(ident(k), fieldType(k))
  for a in aggs:
    let t = case a.kind
      of aggCount: ident"int"
      of aggAvg: ident"float"
      else: fieldType(a.field)
    rowTy.add newIdentDefs(ident(a.alias), t)

  let keyLit = nnkTupleConstr.newTree()
  let rowInit = nnkTupleConstr.newTree()
  for k in keys:
    keyLit.add newDotExpr(recSym, ident(k))
    rowInit.add newTree(nnkExprColonExpr, ident(k), newDotExpr(recSym, ident(k)))
  for a in aggs:
    let init = case a.kind
      of aggSum: newCall(ident"default", fieldType(a.field))
      of aggCount: newLit(0)
      of aggMin, aggMax: newDotExpr(recSym, ident(a.field))
      of aggAvg: newLit(0.0)
    rowInit.add newTree(nnkExprColonExpr, ident(a.alias), init)

  # ---- accumulators ------------------------------------------------------
  let rowsSym = genSym(nskVar, "rows")
  let indexSym = genSym(nskVar, "groupIndex")
  let keySym = genSym(nskLet, "groupKey")
  let posSym = genSym(nskVar, "pos")

  var avgSums, avgCounts, avgDecls: seq[NimNode]
  for i in 0 ..< aggs.len:
    if aggs[i].kind == aggAvg:
      let sumsSym = genSym(nskVar, "avgSum" & $i)
      let countsSym = genSym(nskVar, "avgCount" & $i)
      avgSums.add sumsSym
      avgCounts.add countsSym
      let sumsTy = newTree(nnkBracketExpr, bindSym"Table", keyTy, ident"float")
      let countsTy = newTree(nnkBracketExpr, bindSym"Table", keyTy, ident"int")
      avgDecls.add quote do:
        var `sumsSym`: `sumsTy`
        var `countsSym`: `countsTy`

  var updates = newStmtList()
  var avgPos = 0
  for a in aggs:
    let aliasId = ident(a.alias)
    let access = newDotExpr(newTree(nnkBracketExpr, rowsSym, posSym), aliasId)
    let field = newDotExpr(recSym, ident(a.field))
    case a.kind
    of aggSum:
      updates.add newAssignment(access, newCall(ident"+", access, field))
    of aggCount:
      updates.add newCall(ident"inc", access)
    of aggMin:
      updates.add quote do:
        if `field` < `access`:
          `access` = `field`
    of aggMax:
      updates.add quote do:
        if `field` > `access`:
          `access` = `field`
    of aggAvg:
      let sumsSym = avgSums[avgPos]
      let countsSym = avgCounts[avgPos]
      inc avgPos
      let asFloat = newCall(ident"float", field)
      let sumValue = newCall(bindSym"getOrDefault", sumsSym, keySym)
      let countValue = newCall(bindSym"getOrDefault", countsSym, keySym)
      updates.add quote do:
        `sumsSym`[`keySym`] = `sumValue` + `asFloat`
        `countsSym`[`keySym`] = `countValue` + 1

  # finalise `avg` once the group is complete, then sort by the group keys
  var finalise = newStmtList()
  avgPos = 0
  for a in aggs:
    if a.kind == aggAvg:
      let sumsSym = avgSums[avgPos]
      let countsSym = avgCounts[avgPos]
      inc avgPos
      let rowAt = newTree(nnkBracketExpr, rowsSym, idxSym)
      let target = newDotExpr(rowAt, ident(a.alias))
      let keyOfRow = nnkTupleConstr.newTree()
      for k in keys:
        keyOfRow.add newDotExpr(newTree(nnkBracketExpr, rowsSym, idxSym), ident(k))
      let sumOf = newCall(bindSym"getOrDefault", sumsSym, keySym)
      let countOf = newCall(ident"float",
                            newCall(bindSym"getOrDefault", countsSym, keySym))
      finalise.add quote do:
        block:
          let `keySym` = `keyOfRow`
          `target` = `sumOf` / `countOf`

  var cmpBody = newStmtList()
  for k in keys:
    let aK = newDotExpr(ident"a", ident(k))
    let bK = newDotExpr(ident"b", ident(k))
    cmpBody.add quote do:
      result = cmp(`aK`, `bK`)
      if result != 0: return

  let rowsTy = newTree(nnkBracketExpr, bindSym"seq", rowTy)
  let tableTy = newTree(nnkBracketExpr, bindSym"Table", keyTy, ident"int")

  let cmpFn = lambdaOf(ident"int",
                       [newIdentDefs(ident"a", rowTy), newIdentDefs(ident"b", rowTy)],
                       cmpBody)
  let sortCall = newCall(bindSym"sort", rowsSym, cmpFn)

  let hasKeySym = bindSym"hasKey"
  let avgDeclsNode = newStmtList()
  for d in avgDecls: avgDeclsNode.add d
  result = quote do:
    block:
      var `sampleSym` {.used.}: `T`
      var `rowsSym`: `rowsTy`
      var `indexSym`: `tableTy`
      `avgDeclsNode`
      for `itemSym` in `s`.records:
        let `recSym` = `itemSym`[1]
        let `keySym` = `keyLit`
        var `posSym` = -1
        if `hasKeySym`(`indexSym`, `keySym`):
          `posSym` = `indexSym`[`keySym`]
        else:
          `posSym` = `rowsSym`.len
          `indexSym`[`keySym`] = `posSym`
          `rowsSym`.add `rowInit`
        `updates`
      for `idxSym` in 0 ..< `rowsSym`.len:
        `finalise`
      `sortCall`
      `rowsSym`

#-----------------------------
# Text form
#-----------------------------

type
  TokKind = enum tkIdent, tkString, tkNumber, tkOp, tkPunct
  Token = object
    kind: TokKind
    text: string

  ParsedCond = object
    field: string
    op: CompareOp
    value: string
  ParsedQuery = object
    alternatives: seq[seq[ParsedCond]]   # OR of ANDs
    order: seq[(string, bool)]           # (field, descending)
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
    elif c in {'(', ')'}:
      result.add Token(kind: tkPunct, text: $c)
      inc i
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

func peekTok(toks: seq[Token], pos: int): Token =
  if pos < toks.len: toks[pos] else: Token(kind: tkIdent, text: "")

func atEnd(toks: seq[Token], pos: int): bool =
  pos >= toks.len

func isKeyword(toks: seq[Token], pos: int, kw: string): bool =
  let t = peekTok(toks, pos)
  t.kind == tkIdent and t.text.toUpperAscii == kw

func isPunct(toks: seq[Token], pos: int, p: string): bool =
  let t = peekTok(toks, pos)
  t.kind == tkPunct and t.text == p

proc parseCond(toks: seq[Token], pos: var int): ParsedCond =
  ## `field <op> value` or `field LIKE pattern`.
  if atEnd(toks, pos) or peekTok(toks, pos).kind != tkIdent:
    raise newException(ValueError, "ydbsql: a field name is expected")
  result.field = toks[pos].text
  inc pos
  if atEnd(toks, pos):
    raise newException(ValueError,
                       "ydbsql: an operator is expected after '" & result.field & "'")
  let t = peekTok(toks, pos)
  if t.kind == tkOp:
    result.op = case t.text
      of "=", "==": coEq
      of "!=", "<>": coNe
      of "<": coLt
      of "<=": coLe
      of ">": coGt
      of ">=": coGe
      else: raise newException(ValueError, "ydbsql: unsupported operator '" & t.text & "'")
    inc pos
  elif isKeyword(toks, pos, "LIKE"):
    inc pos
    if atEnd(toks, pos) or peekTok(toks, pos).kind != tkString:
      raise newException(ValueError, "ydbsql: a pattern is expected after LIKE")
    result.op = coLike
    result.value = toks[pos].text
    inc pos
    return
  else:
    raise newException(ValueError,
                       "ydbsql: an operator is expected after '" & result.field & "'")
  if atEnd(toks, pos) or peekTok(toks, pos).kind notin {tkString, tkNumber, tkIdent}:
    raise newException(ValueError, "ydbsql: a value is expected")
  result.value = toks[pos].text
  inc pos

proc parseOr(toks: seq[Token], pos: var int): seq[seq[ParsedCond]]

proc parseTerm(toks: seq[Token], pos: var int): seq[seq[ParsedCond]] =
  ## `( ... )` or a single condition.
  if isPunct(toks, pos, "("):
    inc pos
    result = parseOr(toks, pos)
    if not isPunct(toks, pos, ")"):
      raise newException(ValueError, "ydbsql: ')' is expected")
    inc pos
  else:
    result = @[@[parseCond(toks, pos)]]

proc parseAnd(toks: seq[Token], pos: var int): seq[seq[ParsedCond]] =
  ## `term [AND term ...]` - cross product of the alternatives.
  var terms = @[parseTerm(toks, pos)]
  while isKeyword(toks, pos, "AND"):
    inc pos
    terms.add parseTerm(toks, pos)
  result = @[@[]]
  for t in terms:
    var next: seq[seq[ParsedCond]]
    for a in result:
      for b in t:
        next.add a & b
    result = next

proc parseOr(toks: seq[Token], pos: var int): seq[seq[ParsedCond]] =
  ## `term [OR term ...]` - union of the alternatives.
  result = parseAnd(toks, pos)
  while isKeyword(toks, pos, "OR"):
    inc pos
    result.add parseAnd(toks, pos)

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
    result.alternatives = parseOr(toks, i)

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

  # the text form: values are converted to the field type (`toFieldValue`), so a
  # value that does not fit the field is a compile error, and a `LIKE` pattern
  # stays a string
  var alts: seq[seq[CondSpec]]
  for alt in parsed.alternatives:
    var one: seq[CondSpec]
    for c in alt:
      let lit = newLit(c.value)
      let valueExpr =
        if c.op == coLike: lit
        else:
          newCall(bindSym"toFieldValue",
                  accessChain(newCall(ident"default", rowType), c.field),
                  lit)
      one.add (field: c.field, op: c.op, value: valueExpr,
               extra: newSeq[NimNode]())
    alts.add one
  if alts.len > 0:
    let group = groupStmt(rowType, alts)
    body.add quote do:
      `qSym`.groups.add `group`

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
