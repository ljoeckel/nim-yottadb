import macros
import std/strutils
import std/[json]
import libs/ydbtypes
import libs/ydbimpl
import libs/parsers
import libs/libydb
import zippy
import lz4
import zstd/decompress
import regex as regexlib

when compileOption("profiler"):
  import std/nimprof

const 
    PREFIX_CHARS = {'^', '+', '-', '$', '@'}
    INDIRECTION = "@"
    INDIRECTION_KEYS = "@["
    TIMEOUT = "timeout"
    EMPTY_KEYS = @[]
    EMPTY_STRING = ""
    # Postfixes for Query/prevnode/.. iterators
    COUNT = "COUNT"
    KEY = "KEY"
    KEYS = "KEYS"
    KV = "KV"
    SV = "SV"
    REVERSE = "REVERSE"
    VAL = "VAL"
    # for seq[str|int|float]bool]
    SEQSTRING = "SEQSTRING"
    SEQINT = "SEQINT"
    SEQFLOAT = "SEQFLOAT"
    SEQBOOL = "SEQBOOL"
    # for compression
    GZIP = "GZIP"
    ZLIB = "ZLIB"
    LZ4 = "LZ4"
    ZSTD = "ZSTD"


const
  MAX_RESTARTS = 4

func fasttrim*(str: string): string {.inline.} =
  # remove surrounding whitespace and a pair of double quotes:
  #   ^GBL("os")  ->  os
  var first = 0
  var last = str.len - 1

  # Fast skip whitespace from start
  while first <= last and str[first] == ' ':  # in Whitespace:
    inc first

  # Fast skip whitespace from end
  while last >= first and str[last] == ' ':  # in Whitespace:
    dec last

  # Strip matching double quotes if they exist
  if first < last and str[first] == '"' and str[last] == '"':
    inc first
    dec last

  if first > last:
    return ""
    
  # str.substr(first, last) is cleaner and avoids the extra allocation overhead 
  # of the explicit slice `str[first .. last]` in older Nim versions.
  if first == 0 and last == str.len - 1:
    return str
  else:
    return str.substr(first, last)


proc keysToString(key: var YdbKey): string {.inline.} =
  result = key.globalName
  result.add("(")
  result.add(key.toSeq().join(","))
  result.add(")")


func stringToSeq(s: string): Subscripts {.inline.} =
    # Convert ^Global(1,2,3) -> @["1", "2", "3"]
    # Pre-count subscripts so the result seq never needs to reallocate
    var cap = 1
    for c in s:
        if c == ',': inc cap
    result = newSeqOfCap[string](cap)

    var str: string = newString(s.len)
    var idx = 0
    for c in s:
        if c in {'@', '[', ']', '\\', ' ', '"'} :            
            continue
        elif c == ',':
            result.add(str[0..idx-1])
            idx = 0
        else:
            str[idx] = c
            inc idx

    if idx > 0:
        result.add(str[0..idx-1])


func expandSubsContains(subs: Subscripts): Subscripts =
  # Split every subscript that *contains* a sequence marker '@[..]'
  # (used by the single-variable macros: Get/Data/Increment/Query/Order).
  var needed = false
  for s in subs:
    if INDIRECTION_KEYS in s:
      needed = true
      break
  if not needed: return subs
  result = newSeqOfCap[string](subs.len)
  for s in subs:
    if INDIRECTION_KEYS in s:
      result.add(stringToSeq(s))
    else:
      result.add(s)


func expandSubsPrefix(subs: Subscripts): Subscripts =
  # Split every subscript that *starts* with a sequence marker '@[..]'
  # (used by the multi-variable macros: Set/Kill/Killnode/Delexcl/Lock).
  var needed = false
  for s in subs:
    if s.startsWith(INDIRECTION_KEYS):
      needed = true
      break
  if not needed: return subs
  result = newSeqOfCap[string](subs.len)
  for s in subs:
    if s.startsWith(INDIRECTION_KEYS):
      result.add(stringToSeq(s))
    else:
      result.add(s)


func resolveIndirectionSubs(name: string, rest: Subscripts): (string, Subscripts) =
  # Split an indirection name like "^gbl(1,2)" into ("^gbl", @["1","2", rest...]).
  # Mirrors the former single-variable parser (trim-based, with the historical
  # behavior of appending `rest` after every split part).
  let openPar = name.find('(')
  if openPar != -1:
    let closePar = name.rfind(')')
    var subs: Subscripts
    for idx in name[openPar + 1 ..< closePar].split(','):
      subs.add(fasttrim(idx))
      subs.add(rest)
    result = (name[0 ..< openPar], subs)
  else:
    result = (name, rest)


proc resolveVar(ydbvar: YdbVar): YdbVar =
  ## Single-variable normalization: split indirection names and expand '@[' subscripts.
  result = ydbvar
  if ydbvar.prefix == INDIRECTION:
    let (nm, subs) = resolveIndirectionSubs(ydbvar.name, ydbvar.subscripts)
    result.name = nm
    result.subscripts = subs
  result.subscripts = expandSubsContains(result.subscripts)


proc resolveVarPrefix(ydbvar: YdbVar): YdbVar =
  ## Multi-variable normalization: split indirection names and expand '@[' subscripts.
  result = ydbvar
  if ydbvar.prefix == INDIRECTION:
    let openPar = ydbvar.name.find('(')
    if openPar != -1:
      let closePar = ydbvar.name.rfind(')')
      result.name = ydbvar.name[0 ..< openPar]
      result.subscripts = stringToSeq(ydbvar.name[openPar + 1 ..< closePar]) & ydbvar.subscripts
  result.subscripts = expandSubsPrefix(result.subscripts)


func needsNormalization(v: YdbVar): bool {.inline.} =
  ## Whether `resolveVar` / `resolveVarPrefix` would change the variable.
  ## Only indirection names (`@gbl`, possibly with embedded subscripts) and
  ## subscripts containing the sequence marker `@[` need normalization; for
  ## everything else the `x` procs can work directly on the passed YdbVar and
  ## skip its copy.
  if v.prefix == INDIRECTION: return true
  for s in v.subscripts:
    if INDIRECTION_KEYS in s: return true
  false


func resolvedName(v: YdbVar): string {.inline.} =
  ## Variable name with an `@indirection` name resolved (`Delexcl` needs names,
  ## not keys, so it cannot use `keyOfResolved`).
  if needsNormalization(v): resolveVarPrefix(v).name
  else: v.name


# ----------------------------------------
# DSL postfix vs. regular value operations
# ----------------------------------------
# `.name` after a read is a DSL postfix only when it names a *known* postfix
# (`.int`, `.seqInt`, `.gzip`, ...). Anything else is an ordinary operation on
# the fetched value and is kept outside the fetch: `len(Get ^gbl(1))`,
# `(Get ^gbl(1))[0..10]`, `substr(Get ^gbl(1), 0, 2)`.

# ----------------------------------------
# Postfix vocabulary
# ----------------------------------------
# Every `.postfix` the DSL understands. `getApiName` turns these names into the
# runtime proc name (`get` + `x` + `SEQINT` + `GZIP` -> `getxSEQINTGZIP`), and
# `isPostfixName` uses the same table to tell a DSL postfix from an ordinary
# operation on the fetched value. Adding a postfix means: add a row here and
# write the runtime proc it names (`getx...` / `Queryx...` / `Orderx...`).

type
  PostfixKind = enum
    pkNone,      ## not a DSL postfix
    pkValue,     ## names a proc of its own: `getxSEQINT`, `QueryxKEYS`, ...
    pkReverse,   ## `.reverse`: flag of a traversal, no proc of its own
    pkCompress   ## `.gzip`/`.zlib`/`.lz4`/`.zstd`: decompress the fetched value

  Postfix = object
    name: string        ## upper case token, e.g. "SEQINT"
    kind: PostfixKind

  QueryType = enum
    qtNext,      ## the item itself: key of the node / next subscript
    qtCount,     ## number of items
    qtKey,       ## the full key of the node
    qtKeys,      ## subscripts of the node
    qtKv,        ## (item, value)
    qtValue      ## node value

const
  POSTFIXES = [
    Postfix(name: KEY, kind: pkValue),
    Postfix(name: KEYS, kind: pkValue),
    Postfix(name: KV, kind: pkValue),
    Postfix(name: SV, kind: pkValue),
    Postfix(name: COUNT, kind: pkValue),
    Postfix(name: VAL, kind: pkValue),
    Postfix(name: SEQSTRING, kind: pkValue),
    Postfix(name: SEQINT, kind: pkValue),
    Postfix(name: SEQFLOAT, kind: pkValue),
    Postfix(name: SEQBOOL, kind: pkValue),
    Postfix(name: REVERSE, kind: pkReverse),
    Postfix(name: GZIP, kind: pkCompress),
    Postfix(name: ZLIB, kind: pkCompress),
    Postfix(name: LZ4, kind: pkCompress),
    Postfix(name: ZSTD, kind: pkCompress),
  ]

func postfixKind(upperName: string): PostfixKind =
  ## Kind of the postfix `upperName`; `upperName` must be upper case already.
  for postfix in POSTFIXES:
    if postfix.name == upperName: return postfix.kind
  pkNone

func isPostfixName(node: NimNode): bool =
    ## `.int` / `.seqInt` / `.gzip` / ...: an ident naming a known DSL postfix.
    if node.kind notin {nnkIdent, nnkSym}: return false
    postfixKind(node.strVal.toUpperAscii()) != pkNone

func isYdbPrefixNode(node: NimNode): bool {.inline.} =
    ## `^` (global), `^%` (global whose name starts with `%`) or `@` (indirection)
    node.kind in {nnkIdent, nnkSym} and
        (node.strVal == "^" or node.strVal == "^%" or
         node.strVal == INDIRECTION)

func isIndirectCall(node: NimNode): bool {.inline.} =
    ## `@var(subscripts...)` parses as Call(Prefix(@, var), subs...)
    node.kind == nnkCall and node.len > 0 and node[0].kind == nnkPrefix and
        node[0].len == 2 and isYdbPrefixNode(node[0][0]) and
        node[0][1].kind in {nnkIdent, nnkSym}

func isPostfixChain(node: NimNode): bool =
    ## A read that carries only known DSL postfixes: `gbl(1)`, `gbl(1).seqInt`,
    ## `^gbl(1).seqInt.gzip`, `@var.gzip`, `@var("x").gzip`.
    case node.kind
    of nnkIdent, nnkSym: true
    of nnkCall: node.len > 0 and
        (node[0].kind in {nnkIdent, nnkSym} or isIndirectCall(node))
    of nnkDotExpr:
        node.len == 2 and isPostfixName(node[1]) and isPostfixChain(node[0])
    of nnkPrefix:
        node.len == 2 and isYdbPrefixNode(node[0]) and isPostfixChain(node[1])
    else: false

func isYdbReadExpr(node: NimNode): bool =
    ## `^Global`, `^Global(..)`, `@var`, `@var(..)`, each optionally followed
    ## by DSL postfixes: `^Global(..).seqInt`, `@var.gzip`, ...
    case node.kind
    of nnkDotExpr:
        node.len == 2 and isPostfixName(node[1]) and isYdbReadExpr(node[0])
    of nnkPrefix:
        node.len == 2 and isYdbPrefixNode(node[0]) and isPostfixChain(node[1])
    of nnkCall:
        isIndirectCall(node)
    else:
        false

func isValueOp(node: NimNode): bool {.inline.} =
    ## An operation applied to the fetched value: `.field`, `.proc(args)` or
    ## indexing/slicing `[..]`.
    case node.kind
    of nnkDotExpr, nnkBracketExpr: node.len > 0
    of nnkCall: node.len > 0 and node[0].kind in {nnkDotExpr, nnkBracketExpr}
    else: false

# Type conversions used by the DSL (`.int`, `.float`, ...). The procs are
# deliberately *not* named after the type: a `proc float(s: string)` shadows
# the `float` type, so `float(x)` conversions, `float.high` and even
# `Table[int, ..]` in importing modules resolve to the proc instead.
const
    CONVERSIONS = [("int", "toInt"), ("int8", "toInt8"), ("int16", "toInt16"),
                   ("int32", "toInt32"), ("int64", "toInt64"),
                   ("uint", "toUint"), ("uint8", "toUint8"),
                   ("uint16", "toUint16"), ("uint32", "toUint32"),
                   ("uint64", "toUint64"), ("float", "toFloat"), ("float32", "toFloat32"),
                   ("float64", "toFloat64"), ("bool", "toBool")]

func conversionProc(name: string): string =
    ## `int` / `.Int` -> `toInt`; "" when `name` is not a type conversion.
    if name.len == 0: return ""
    let lower = name.toLowerAscii()
    for conversion in CONVERSIONS:
        if conversion[0] == lower: return conversion[1]
    ""

func isReadBase(node: NimNode): bool =
    ## Expressions the `Get` macro accepts as a key: `^gbl(..)`, `@var`,
    ## `@var(..)`, a local variable `var` / `var(..)`, an indirection string or
    ## a tuple with attributes (`Get (^gbl, default=1)`).
    node.kind in {nnkIdent, nnkSym, nnkCall, nnkPrefix, nnkStrLit, nnkPar,
                  nnkTupleConstr}

proc splitValueOps(node: NimNode; base: var NimNode; ops: var seq[NimNode];
                   anyBase = false): bool =
    ## Split the value operations off a read expression. `base` is the read
    ## itself (known postfixes stay attached), `ops` are re-applied outside:
    ##   `^gbl(..).len`         -> base `^gbl(..)`, ops @[.len]
    ##   `^gbl(..)[0..10]`      -> base `^gbl(..)`, ops @[[0..10]]
    ##   `^gbl(..).substr(0,2)` -> base `^gbl(..)`, ops @[.substr(0,2)]
    ##   `@var[0..10]`          -> base `@var`,     ops @[[0..10]]
    ## `^gbl(..).seqInt.len` becomes `len(Get ^gbl(..).seqInt)`.
    ## With `anyBase` (used by `Get`) any key expression is accepted, so
    ## `Get local(1).int` becomes `toInt(Get local(1))`.
    ops.setLen(0)
    var inner: NimNode
    var prefix: NimNode
    if node.kind == nnkPrefix and node.len == 2 and isYdbPrefixNode(node[0]):
        # `^`/`@` swallow the chain: `^gbl(..)[0..10]` == Prefix(^, BracketExpr)
        prefix = node[0]
        inner = node[1]
    elif anyBase and node.kind == nnkPrefix and node.len == 2 and
            node[0].kind in {nnkIdent, nnkSym} and node[0].strVal == "$":
        # YottaDB special variables parse like `^`: `$TRESTART.int` is
        # Prefix($, DotExpr(.., int)). Only handled for `Get` - inside a `ydb:`
        # block `$x` is Nim's `$` operator.
        prefix = node[0]
        inner = node[1]
    else:
        inner = node
    while isValueOp(inner) and not isPostfixChain(inner):
        ops.add(inner)
        if inner.kind == nnkCall:   # `.f(args)`: its callee dot is consumed too
            inner = inner[0][0]
        else:
            inner = inner[0]
    if ops.len == 0:
        return false
    while inner.kind == nnkPar and inner.len == 1:
        inner = inner[0]
    if prefix != nil:
        base = newTree(nnkPrefix, prefix, inner)
        return true
    if (anyBase and isReadBase(inner)) or isYdbReadExpr(inner):
        base = inner
        return true
    ops.setLen(0)          # not a read at all -> leave the expression alone
    false

proc applyValueOps(read: NimNode; ops: seq[NimNode]): NimNode =
    ## Re-attach the operations of `^gbl(..).a[0].b(1)` to the fetched value.
    ## Type conversions (`.int`, `.Int`, `.float`, ...) map to `toInt`,
    ## `toFloat`, ...
    result = read
    for i in countdown(ops.high, 0):
        let op = ops[i]
        case op.kind
        of nnkDotExpr:
            let conv = conversionProc(op[1].strVal)
            if conv.len > 0:
                result = newCall(ident(conv), result)
            else:
                result = newTree(nnkDotExpr, result, op[1])
        of nnkBracketExpr:
            var bracket = newTree(nnkBracketExpr, result)
            for j in 1 ..< op.len: bracket.add(op[j])
            result = bracket
        of nnkCall:            # `.f(args)` -> `f(value, args)`
            var call = newTree(nnkCall, newTree(nnkDotExpr, result, op[0][1]))
            for j in 1 ..< op.len: call.add(op[j])
            result = call
        else:
            discard

# ------------------
# Macro procs
# ------------------
# proc exploreNode(node: NimNode) =
#     for n in node:
#         echo "  ", repr(n), "' (", n.kind,")"
#         if n.len > 0:
#             for nn in n:
#                 echo "     ", repr(nn), "' (", nn.kind,")"

# ------------------
# Macro procs
# ------------------
# ----------------------
# DSL statement parser
# ----------------------
# Every DSL statement is parsed straight into `VarSpec`s and emitted as a
# `YdbVar(...)` object constructor. Structural parts (prefix, name, literal
# subscripts) are resolved at compile time, runtime expressions (e.g. `$id`)
# are kept as-is.

type
  VarSpec = object
    ## One variable of a DSL statement: `^GBL(1, $id).seqInt = "x"`.
    prefix: NimNode         ## "^", "^%", "@", "$", "+^", "-^" (string literal) or nil
    name: NimNode           ## literal name or runtime expression (`@gbl`)
    value: NimNode          ## `= value`, `default=..`, `by=..` or nil
    subs: seq[NimNode]      ## subscript expressions
    postfixes: seq[string]  ## DSL postfix chain: `.seqInt.gzip` -> @[seqInt, gzip]
    isAttr: bool            ## `timeout=..` entry of a `Lock`, not a variable

  VarBuilder = object
    ## The variables of one DSL statement plus the attributes following them.
    vars: seq[VarSpec]
    cur: VarSpec
    single: bool            ## one variable only: attributes become its value

proc flush(b: var VarBuilder) =
  ## Finish the variable being parsed, if any.
  if b.cur.name != nil:
    b.vars.add move(b.cur)
    b.cur = VarSpec()

func isDollar(node: NimNode): bool {.inline.} =
  ## `$x` parses as `Prefix($, x)` and already is a string expression.
  node.kind == nnkPrefix and node.len == 2 and node[0].strVal == "$"

proc addSub(b: var VarBuilder; node: NimNode) =
  ## One subscript: string literals and string expressions stay as they are,
  ## everything else is converted with `$` at runtime.
  case node.kind
  of nnkStrLit, nnkPrefix:
    b.cur.subs.add(node)
  of nnkIdent, nnkInfix, nnkDotExpr, nnkIntLit, nnkFloatLit, nnkCharLit,
     nnkBracketExpr:
    b.cur.subs.add(newCall(ident"$", node))
  else:
    error("unsupported subscript expression: " & $node.kind, node)

proc parseVar(b: var VarBuilder; node: NimNode)

proc parseBracket(b: var VarBuilder; node: NimNode) =
  ## `@["a", 4711]` in subscript position: the array elements are the subscripts.
  for child in node:
    case child.kind
    of nnkPrefix: b.cur.subs.add(newCall(ident"$", child[1]))
    of nnkIdent, nnkInfix: b.cur.subs.add(newCall(ident"$", child))
    else: b.parseVar(child)

proc addSubExpr(b: var VarBuilder; node: NimNode) =
  ## One subscript of an indirection call, which may be an `@[..]` array:
  ## `@gbl(@["A", id])`.
  if node.kind == nnkPrefix and node.len == 2 and
      node[0].strVal == INDIRECTION and node[1].kind == nnkBracket:
    b.parseBracket(node[1])
  else:
    b.addSub(node)

proc parseVar(b: var VarBuilder; node: NimNode) =
  ## Parse one variable expression: `^gbl(..)`, `@var`, `local(..)`, ...
  case node.kind
  of nnkPar, nnkTupleConstr:       # `(^gbl, default=4711)`, redundant parens
    for child in node: b.parseVar(child)

  of nnkStmtList:                  # `Set:` / `Kill:` block
    for child in node:
      b.parseVar(child)
      b.flush()

  of nnkCurly:                     # `{ ^A, ^B, timeout=1 }`: one variable each
    for child in node:
      b.parseVar(child)
      b.flush()

  of nnkPrefix:
    if node.len == 2 and node[0].strVal == INDIRECTION and node[1].kind == nnkBracket:
      # `^gbl(@["abc", 4711])`: the '@' marks an array argument, not indirection
      b.parseBracket(node[1])
    else:
      b.cur.prefix = newLit(node[0].strVal)
      b.parseVar(node[1])

  of nnkIdent, nnkInfix:           # `localvar`, `@localvar`
    if b.cur.prefix != nil and b.cur.prefix.strVal == INDIRECTION:
      b.cur.name = node            # indirection name, resolved at runtime
    elif b.cur.name == nil:
      b.cur.name = newLit(node.strVal)
    else:
      b.cur.subs.add(newLit(node.strVal))

  of nnkCall:
    if node.len > 1 and node[0].kind == nnkPrefix and node[0].len == 2 and
        node[0][0].strVal == INDIRECTION:
      # `@gbl(1, 2)` / `@GLOBAL($txid, $tnr)`: indirection with subscripts
      b.cur.prefix = newLit(INDIRECTION)
      b.cur.name = node[0][1]
      for i in 1 ..< node.len:
        if isDollar(node[i]): b.cur.subs.add(newCall(ident"$", node[i][1]))
        else: b.addSubExpr(node[i])
    elif node.len > 1 and node[1].kind == nnkPrefix and node[1].len == 2 and
        node[1][0].strVal == INDIRECTION:
      # `^gbl(@["a", 4711])`: the first subscript is an array
      b.cur.name = newLit(node[0].strVal)
      for i in 1 ..< node.len: b.parseVar(node[i])
    else:
      b.cur.name = newLit(node[0].strVal)
      for i in 1 ..< node.len: b.addSub(node[i])

  of nnkAsgn:                      # `Set: ^gbl(1) = "x"`
    b.parseVar(node[0])
    b.cur.value = newCall(ident"$", node[1])

  of nnkExprEqExpr:                # `default=..`, `by=..`, `timeout=..`
    let value = newCall(ident"$", node[1])
    if b.single:
      b.cur.value = value          # `Get (^X, default=1)`, `Increment (^X, by=5)`
    else:
      b.vars.add VarSpec(isAttr: true, name: newLit(node[0].strVal), value: value)

  of nnkDotExpr:                   # `.seqInt`, `.gzip`, ...
    b.parseVar(node[0])
    b.cur.postfixes.add(node[1].strVal)

  of nnkIntLit, nnkFloatLit, nnkCharLit:
    let value = newCall(ident"$", node)
    if b.cur.name == nil: b.cur.name = value else: b.cur.subs.add(value)

  of nnkStrLit:
    if b.cur.name == nil: b.cur.name = node else: b.cur.subs.add(node)

  of nnkBracket:
    b.parseBracket(node)

  of nnkDiscardStmt:
    discard

  else:
    error("unsupported node kind: " & $node.kind, node)

# ----------------------------
# Compile-time YdbVar builders
# ----------------------------
# The macros emit a `YdbVar(...)` object constructor per variable instead of a
# flat varargs string array that has to be parsed at runtime. Structural parts
# (prefix, name, literal subscripts) are resolved here at compile time; runtime
# expressions (e.g. `$id`) are kept as-is.

proc concatStr(a, b: NimNode): NimNode =
  # Constant-fold `a & b` when both sides are string literals, otherwise emit `&`.
  if a.kind == nnkStrLit and b.kind == nnkStrLit:
    result = newLit(a.strVal & b.strVal)
  else:
    result = newCall(ident"&", a, b)


proc ydbVar*(prefix, name, value, typdesc: string, subscripts: Subscripts): YdbVar {.inline.} =
  # Runtime constructor emitted by the macros to build a YdbVar directly.
  result = YdbVar(prefix: prefix, name: name, value: value, typdesc: typdesc, subscripts: subscripts)


proc makeYdbVar(prefix, name, value: NimNode, subscripts: seq[NimNode]): NimNode =
  # Emit an object constructor `YdbVar(...)` instead of a `ydbVar(...)` proc
  # call: the compiler moves the subscript seq into the object, while the proc
  # call would deep-copy it (one allocation per DSL statement).
  var arr = newTree(nnkBracket)
  for s in subscripts:
    arr.add(s)
  result = newTree(nnkObjConstr, bindSym"YdbVar")
  if prefix != nil:
    result.add(newTree(nnkExprColonExpr, ident"prefix", prefix))
  if name != nil:
    result.add(newTree(nnkExprColonExpr, ident"name", name))
  if value != nil:
    result.add(newTree(nnkExprColonExpr, ident"value", value))
  result.add(newTree(nnkExprColonExpr, ident"subscripts",
                     newTree(nnkPrefix, ident"@", arr)))


proc varName(spec: VarSpec): NimNode =
  ## The `name` field of the emitted `YdbVar`: the prefix is folded into the
  ## name (`^` & "GBL" -> "^GBL"), an indirection name stays a runtime value.
  if spec.prefix == nil: return spec.name
  let pfx = spec.prefix.strVal
  if pfx.len == 0 or pfx == INDIRECTION: return spec.name
  if pfx[0] in {'+', '-'}:                             # `+^GBL`, `-localvar`
    return concatStr(newLit(pfx[1..^1]), spec.name)
  if spec.name.kind == nnkStrLit and spec.name.strVal.startsWith(pfx):
    return spec.name        # a literal that already carries the prefix
  concatStr(spec.prefix, spec.name)


proc buildVar(spec: VarSpec): NimNode =
  ## `YdbVar(...)` object constructor for one variable.
  var s = spec
  if s.prefix == nil and s.subs.len == 0 and
      s.name != nil and s.name.kind == nnkStrLit:
    # A lone string literal carries the whole key: `Get "^GBL(1,2)"`
    let str = s.name.strVal
    let openPar = str.find('(')
    if openPar != -1:
      let closePar = str.rfind(')')
      for idx in str[openPar + 1 ..< closePar].split(','):
        s.subs.add(newLit(fasttrim(idx)))
      s.name = newLit(str[0 ..< openPar])
    elif str.len > 0 and str[0] in PREFIX_CHARS:
      s.prefix = newLit($str[0])
  makeYdbVar(s.prefix, varName(s), s.value, s.subs)


proc buildVars(b: VarBuilder): NimNode =
  ## `YdbVar(...)` for a single variable (no seq needed) or `@[..]` for several.
  ## Attribute entries (`timeout=..`) are not variables and are skipped.
  var vars: seq[NimNode]
  for spec in b.vars:
    if not spec.isAttr: vars.add buildVar(spec)
  if vars.len == 1:
    return vars[0]
  var arr = newTree(nnkBracket)
  for v in vars:
    arr.add(v)
  newTree(nnkPrefix, ident"@", arr)


proc parseSingleVar(node: NimNode): VarSpec =
  ## The one variable of `Get`, `Data`, `Increment`, `Query`, `Order`, ...
  var b = VarBuilder(single: true)
  b.parseVar(node)
  b.flush()
  if b.vars.len != 1:
    error("expected exactly one variable", node)
  b.vars[0]


proc parseStmts(body: NimNode): VarBuilder =
  ## The variables of a `Set:`, `Kill:`, `Lock:`, ... statement.
  result.parseVar(body)
  result.flush()


proc getApiName(basename: string; spec: var VarSpec): (string, bool) =
  ## Compose the runtime proc name from the DSL postfix chain that `parseVar`
  ## collected, e.g. `Get ^Seq(1).seqInt.gzip` -> `getxSEQINTGZIP`. The postfix
  ## names come from the `POSTFIXES` table; the compression postfix is appended
  ## last, so it is position-independent (`.seqInt.gzip` == `.gzip.seqInt`).
  var apiName = basename & "x"
  var secondArg: string
  var reverse: bool
  for i in countdown(spec.postfixes.high, 0):
    let arg = spec.postfixes[i].toUpperAscii()
    case postfixKind(arg)
    of pkValue:
      apiName.add(arg)
    of pkReverse:
      reverse = true
    of pkCompress:
      secondArg = arg
    of pkNone:
      error("unsupported postfix '" & arg & "'")
  spec.postfixes.setLen(0)
  if secondArg.len > 0:
    apiName.add(secondArg)
  (apiName, reverse)


func getTimeout(arg: string): int =
    ## `timeout=..` of a `Lock`: seconds with fraction (`2.5`) or an integer
    ## (`< YDB_LOCK_TIMEOUT`). Invalid values and 0 mean "use the default".
    result = YDB_LOCK_TIMEOUT
    try:
      if arg.contains('.'):
        let nsec = parseFloat(arg) * 1_000_000_000
        if nsec <= 2.147e9: result = nsec.int
      else:
        let millis = parseFastInt(arg)
        if millis <= YDB_LOCK_TIMEOUT: result = millis
    except:
      discard
    if result == 0: result = YDB_LOCK_TIMEOUT

# ----------------------------------------
# YdbVar -> YdbKey bridge
# ----------------------------------------
# The DSL describes a variable as (name, subscripts) in a `YdbVar`, while the
# database API works on a reusable `YdbKey`. Point operations go through a
# per-thread scratch key that only *views* the `YdbVar`'s strings
# (`setKeyView`), so a DSL statement neither allocates nor copies.

var dslKey {.threadvar.}: YdbKey

proc keyOf(v: YdbVar): var YdbKey =
  ## Thread-local key for the variable `v`.
  ##
  ## Zero-copy: the key's buffers point straight into `v.name`/`v.subscripts`.
  ## The key is reused by the next `keyOf` call in this thread and is only valid
  ## as long as `v` is alive, so use it immediately within the same statement;
  ## traversal code keeps its own owned key and is unaffected.
  dslKey.setKeyView(v.name, v.subscripts)
  result = dslKey

proc keyOf(name: string, subs: openArray[string]): var YdbKey =
  ## Thread-local key for `name` + `subs` (same lifetime rules as `keyOf(YdbVar)`).
  dslKey.setKeyView(name, subs)
  result = dslKey

# --------------------------------------
# Indirection resolution
# --------------------------------------
# An indirection variable (`@gbl`) carries the global name as a runtime string,
# which may itself contain subscripts (`"^GBL(1,2)"`). Resolving that on every
# operation - split the name, trim the parts, build the subscript seq - costs
# more than the database call it decorates, although the name is normally the
# same on every iteration of a loop.
#
# So the parse is cached per thread (one entry: the name used last) and the
# common cases need no allocation at all:
#   * a name without embedded subscripts (`"^GBL"`) needs no resolution,
#   * a cached name with embedded subscripts is viewed directly as long as the
#     DSL statement adds no subscripts of its own.
type IndirectionCache = object
  name: string        # the indirection name this entry was parsed from
  base: string        # name without embedded subscripts ("^GBL")
  subs: Subscripts    # embedded subscripts, `resolveVar` rules
  subsM: Subscripts   # embedded subscripts, `resolveVarPrefix` rules
  hasSubs: bool       # `name` contains "(..)"
  valid: bool

var indCache {.threadvar.}: IndirectionCache

# Subscripts resolved at runtime, owned by this thread so that a key built from
# them stays valid until the database call that consumes it has returned.
var dslSubs {.threadvar.}: Subscripts

proc cacheIndirection(name: string) =
  ## Parse `name` into the thread-local cache, unless it is already there.
  if indCache.valid and indCache.name == name: return
  let openPar = name.find('(')
  indCache.valid = false
  indCache.hasSubs = openPar != -1
  indCache.subs.setLen(0)
  indCache.subsM.setLen(0)
  if openPar == -1:
    indCache.base = name
  else:
    let closePar = name.rfind(')')
    indCache.base = name[0 ..< openPar]
    let inner = name[openPar + 1 ..< closePar]
    # `resolveVar` splits and trims, `resolveVarPrefix` uses `stringToSeq`:
    # keep both flavours so that a cached name behaves exactly like before.
    for idx in inner.split(','):
      indCache.subs.add(fasttrim(idx))
    indCache.subsM = stringToSeq(inner)
  indCache.name = name
  indCache.valid = true

func hasIndirectSubs(subs: openArray[string], multi: static bool): bool {.inline.} =
  ## `true` when a subscript carries the `@[..]` sequence marker.
  for s in subs:
    when multi:
      if s.startsWith(INDIRECTION_KEYS): return true
    else:
      if INDIRECTION_KEYS in s: return true
  false

proc keyOfResolved(ydbvar: YdbVar, multi: static bool): var YdbKey =
  ## Thread-local key for `ydbvar`, resolving an `@indirection` name and any
  ## `@[..]` subscripts at runtime. Same lifetime rules as `keyOf`.
  ##
  ## `multi` selects the rules of `resolveVarPrefix` (Set, Kill, Killnode,
  ## Lock, ...) instead of those of `resolveVar` (Get, Data, Increment).
  template addSub(s: string) =
    when multi:
      if s.startsWith(INDIRECTION_KEYS): dslSubs.add(stringToSeq(s))
      else: dslSubs.add(s)
    else:
      if INDIRECTION_KEYS in s: dslSubs.add(stringToSeq(s))
      else: dslSubs.add(s)

  if ydbvar.prefix != INDIRECTION:
    if not hasIndirectSubs(ydbvar.subscripts, multi):
      result = keyOf(ydbvar)               # plain `^GBL(..)`: nothing to resolve
      return
    dslSubs.setLen(0)
    for s in ydbvar.subscripts: addSub(s)
    result = keyOf(ydbvar.name, dslSubs)   # only `@[..]` subscripts to expand
    return

  # `@gbl`: the variable name is a runtime string
  cacheIndirection(ydbvar.name)
  if not indCache.hasSubs:
    if not hasIndirectSubs(ydbvar.subscripts, multi):
      result = keyOf(indCache.base, ydbvar.subscripts)
      return
    dslSubs.setLen(0)
    for s in ydbvar.subscripts: addSub(s)
    result = keyOf(indCache.base, dslSubs)
    return

  # the name carries the subscripts: "^GBL(1,2)"
  when multi:
    if ydbvar.subscripts.len == 0 and not hasIndirectSubs(indCache.subsM, multi):
      result = keyOf(indCache.base, indCache.subsM)
      return
  else:
    if ydbvar.subscripts.len == 0 and not hasIndirectSubs(indCache.subs, multi):
      result = keyOf(indCache.base, indCache.subs)
      return

  # subscripts of the name plus the ones written in the DSL statement
  dslSubs.setLen(0)
  when multi:
    for s in indCache.subsM: addSub(s)
    for s in ydbvar.subscripts: addSub(s)
  else:
    # historical `resolveVar` rule: the extra subscripts follow every part
    for s in indCache.subs:
      addSub(s)
      for r in ydbvar.subscripts: addSub(r)
  result = keyOf(indCache.base, dslSubs)

# --------------------------------------
# macros call's one of this for each macro
# ----------------------------------------

#================
# Data
#================
proc datax*(ydbvar: YdbVar): int =
    ydb_data(keyOfResolved(ydbvar, false))

macro Data*(body: untyped): untyped =
    newCall(ident"datax", buildVar(parseSingleVar(body)))

#================
# Get
#================
proc getx*(ydbvar: YdbVar): string {.inline.} =
    result = ydb_get(keyOfResolved(ydbvar, false))
    if result.len == 0 and ydbvar.value.len > 0:
        return ydbvar.value # return 'default value' if nothing found


func splitSeqValue(s: string, trim = false): seq[string] =
    # Normalize the two storage formats of a comma-separated value into clean
    # tokens, deciding the format only once:
    #   A,B,C,D...          (saved via `join(seq, ",")`)    -> @["A","B","C",...]
    #   @["A", "B", "C", ...]  (saved via `Set: ^x(1) = seq`) -> @["A","B","C",...]
    # `trim` also trims the plain format; used for numbers, where surrounding
    # whitespace is never part of the value (strings keep it verbatim).
    if s.startsWith(INDIRECTION_KEYS):
        # strip the surrounding @[ ] and trim quotes/whitespace per element
        result = s[2 .. ^2].split(',')
        for i in 0 ..< result.len:
            result[i] = fasttrim(result[i])
    elif trim:
        result = s.split(',')
        for i in 0 ..< result.len:
            result[i] = fasttrim(result[i])
    else:
        result = s.split(',')


# --- Fast single pass parsers ------------------------------------------------
# `splitSeqValue` allocates one string per element (and `fasttrim` a second one
# in the `@[..]` format), which dominates bulk reads: a 100k element value costs
# ~3.2 ms instead of ~0.8 ms for `.seqInt`, ~4.4 ms instead of ~1.4 ms for
# `.seqString`.
#
# The parsers below scan the element area of the *well formed* formats straight
# into the result and fall back to `splitSeqValue` whenever they see something
# they do not understand (empty value, empty token, junk, overflow, exponent,
# ...), so the behaviour of odd values is unchanged.

func tokenArea(s: string): tuple[first, last: int, atFormat, ok: bool] =
    ## Locate the element area `s[first ..< last]` of the two storage formats.
    ## `ok == false` means the layout is not one we handle -> caller falls back.
    if s.len >= 2 and s[0] == '@' and s[1] == '[':
        if s.len < 3 or s[^1] != ']': return (0, 0, true, false)
        return (2, s.len - 1, true, true)
    (0, s.len, false, true)


proc parseSeqTokens[T](s: string): seq[T] =
    ## Token based parsing (the previous implementation), used as the fallback
    ## for values the fast scanners do not recognise. Keeps the historical
    ## behaviour, including the swallowed parse error.
    when T is string:
        result = splitSeqValue(s)
    else:
        let tokens = splitSeqValue(s, trim = true)
        result = newSeq[T](tokens.len)
        try:
            for i in 0 ..< tokens.len:
                when T is int:
                    result[i] = parseFastInt(tokens[i])
                when T is float:
                    result[i] = parseFastFloat(tokens[i])
                when T is bool:
                    result[i] = parseFastBool(tokens[i])
        except:
            echo "ERROR: parseSeq: Could not parse seq to numbers"


proc parseIntsFast(s: string): seq[int] =
    const UIntHigh = 9223372036854775808'u64    # |low(int)| as unsigned
    let (first, last, atFormat, ok) = tokenArea(s)
    if not ok: return parseSeqTokens[int](s)

    result = newSeqOfCap[int](s.len div 2 + 1)
    var i = first
    var u = 0'u64             # digits of the current token
    var digits = 0
    var neg = false
    var signSeen = false
    var have = false          # current token has at least one digit
    var closed = false        # digits were terminated: only ',' may follow
    while i < last:
        let c = s[i]
        case c
        of '0' .. '9':
            if closed: return parseSeqTokens[int](s)          # "1 2"
            if digits >= 19: return parseSeqTokens[int](s)    # cannot fit a int64
            u = u * 10'u64 + uint64(ord(c) - ord('0'))
            inc digits
            have = true
        of ' ', '"':
            if c == '"' and not atFormat: return parseSeqTokens[int](s)
            if have: closed = true
            elif signSeen: return parseSeqTokens[int](s)      # "- 5"
        of ',':
            if not have: return parseSeqTokens[int](s)        # "", "1,,2", "1,2,"
            if neg:
                if u > UIntHigh: return parseSeqTokens[int](s)
                result.add (if u == UIntHigh: low(int) else: -int(u))
            else:
                if u > uint64(high(int)): return parseSeqTokens[int](s)
                result.add int(u)
            u = 0'u64; digits = 0; neg = false; signSeen = false; have = false; closed = false
        of '-', '+':
            if have or closed or signSeen: return parseSeqTokens[int](s)
            neg = c == '-'
            signSeen = true
        else:
            return parseSeqTokens[int](s)
        inc i
    if not have: return parseSeqTokens[int](s)                # empty value
    if neg:
        if u > UIntHigh: return parseSeqTokens[int](s)
        result.add (if u == UIntHigh: low(int) else: -int(u))
    else:
        if u > uint64(high(int)): return parseSeqTokens[int](s)
        result.add int(u)


proc parseFloatsFast(s: string): seq[float] =
    let (first, last, atFormat, ok) = tokenArea(s)
    if not ok: return parseSeqTokens[float](s)

    result = newSeqOfCap[float](s.len div 4 + 1)
    var i = first
    var ip = 0.0              # integer part
    var fr = 0.0              # fraction digits
    var scale = 1.0
    var digits = 0
    var neg = false
    var signSeen = false
    var haveDot = false
    var closed = false
    while i < last:
        let c = s[i]
        case c
        of '0' .. '9':
            if closed: return parseSeqTokens[float](s)
            if digits >= 14: return parseSeqTokens[float](s)   # precision guard
            let d = float(ord(c) - ord('0'))
            if haveDot:
                fr = fr * 10.0 + d
                scale *= 10.0
            else:
                ip = ip * 10.0 + d
            inc digits
        of '.':
            if haveDot or closed: return parseSeqTokens[float](s)
            haveDot = true
        of ' ', '"':
            if c == '"' and not atFormat: return parseSeqTokens[float](s)
            if digits > 0: closed = true
            elif signSeen: return parseSeqTokens[float](s)
        of ',':
            if digits == 0: return parseSeqTokens[float](s)
            result.add (if neg: -(ip + fr / scale) else: ip + fr / scale)
            ip = 0.0; fr = 0.0; scale = 1.0; digits = 0
            neg = false; signSeen = false; haveDot = false; closed = false
        of '-', '+':
            if digits > 0 or closed or haveDot or signSeen:
                return parseSeqTokens[float](s)
            neg = c == '-'
            signSeen = true
        else:
            return parseSeqTokens[float](s)                    # e/E -> parseFloat
        inc i
    if digits == 0: return parseSeqTokens[float](s)
    result.add (if neg: -(ip + fr / scale) else: ip + fr / scale)


func spanIsTrue(s: string, a, b: int): bool {.inline.} =
    ## `parseFastBool` on the token `s[a ..< b]` (no temporary string).
    case b - a
    of 1: s[a] == '1' or s[a] == 'T' or s[a] == 't'
    of 4:
        (s[a] == 't' or s[a] == 'T') and
        (s[a+1] == 'r' or s[a+1] == 'R') and
        (s[a+2] == 'u' or s[a+2] == 'U') and
        (s[a+3] == 'e' or s[a+3] == 'E')
    else: false


proc parseBoolsFast(s: string): seq[bool] =
    let (first, last, atFormat, ok) = tokenArea(s)
    if not ok: return parseSeqTokens[bool](s)

    result = newSeqOfCap[bool](s.len div 4 + 1)
    var i = first
    var a = -1                # start of the current token (-1: none)
    var b = -1                # end of the current token (exclusive)
    while i < last:
        let c = s[i]
        if c == ',':
            result.add (if a < 0: false else: spanIsTrue(s, a, b))
            a = -1; b = -1
        elif c == ' ' or (c == '"' and atFormat):
            discard
        else:
            if a < 0: a = i
            b = i + 1
        inc i
    result.add (if a < 0: false else: spanIsTrue(s, a, b))


proc parseStringsFast(s: string): seq[string] =
    let (first, last, atFormat, ok) = tokenArea(s)
    if not ok: return parseSeqTokens[string](s)
    if first >= last: return @[""]        # `"".split(',')` is one empty element

    result = newSeqOfCap[string](s.len div 8 + 1)
    var i = first
    while true:
        var a = i
        var b = i
        while b < last and s[b] != ',': inc b
        var e = b
        if atFormat:
            # the `@[..]` format is stored quoted and space separated
            while a < e and s[a] == ' ': inc a
            while e > a and s[e - 1] == ' ': dec e
            if e - a >= 2 and s[a] == '"' and s[e - 1] == '"':
                inc a; dec e
        let n = e - a
        var t = newString(n)
        if n > 0: copyMem(addr t[0], unsafeAddr s[a], n)
        result.add t
        if b >= last: break
        i = b + 1


proc uncompressZstd(data: string): string =
    ## `zstd` hands out a raw buffer that has to be copied and freed by us.
    var dctx = new_decompress_context()
    let buf = decompress(dctx, data)
    if buf.len > 0:
        result = newString(buf.len)
        copyMem(result[0].addr, buf[0].unsafeAddr, buf.len)
    discard free_context(dctx)


proc uncompressData*(algo: static string, data: string): string =
    ## Decompress `data` with the algorithm named by a DSL postfix
    ## (`.gzip`, `.zlib`, `.lz4`, `.zstd`). `algo` is a compile-time constant,
    ## so an unsupported name is a compile error instead of a silent fallback.
    when algo in ["gzip", "zlib"]:
        zippy.uncompress(data)
    elif algo == "lz4":
        lz4.uncompress(data)
    elif algo == "zstd":
        uncompressZstd(data)
    else:
        {.error: "unsupported compression algorithm".}


proc parseSeq[T](algo: static string, ydbvar: YdbVar): seq[T] =
    ## Read the value of `ydbvar` and parse it into a seq; `algo` is the
    ## compression postfix (`""` = plain value).
    let dbdata =
        when algo.len == 0: getx(ydbvar)
        else: uncompressData(algo, getx(ydbvar))

    when T is string:
        result = parseStringsFast(dbdata)
    elif T is int:
        result = parseIntsFast(dbdata)
    elif T is float:
        result = parseFloatsFast(dbdata)
    elif T is bool:
        result = parseBoolsFast(dbdata)
    else:
        result = parseSeqTokens[T](dbdata)


# The generated proc name is composed of the postfix tokens: `.seqString` ->
# `getxseqString`, `.seqInt.gzip` -> `getxseqIntGzip`, ... (Nim compares
# identifiers case-insensitively, so `getxSEQSTRINGGZIP` finds them.)
template defineGetSeq(typeName: untyped) =
  proc `getxseq typename`*(ydbvar: YdbVar): seq[typeName] =
    parseSeq[typeName]("", ydbvar)
  # Postfix: .seqString.gzip / .seqInt.gzip / ...
  proc `getxseq typeName gzip`*(ydbvar: YdbVar): seq[typeName] =
    parseSeq[typeName]("gzip", ydbvar)
  # Postfix: .seqString.zlib / .seqInt.zlib / ...
  proc `getxseq typeName zlib`*(ydbvar: YdbVar): seq[typeName] =
    parseSeq[typeName]("zlib", ydbvar)
  proc `getxseq typeName lz4`*(ydbvar: YdbVar): seq[typeName] =
    parseSeq[typeName]("lz4", ydbvar)
  proc `getxseq typeName zstd`*(ydbvar: YdbVar): seq[typeName] =
    parseSeq[typeName]("zstd", ydbvar)

defineGetSeq(string)
defineGetSeq(int)
defineGetSeq(float)
defineGetSeq(bool)


# --- Decompression, string level
# Counterparts of the yottadb.gzip/zlib/lz4/zstd compression procs.

proc decompressGzip*(data: string): string =
    uncompressData("gzip", data)

proc decompressZlib*(data: string): string =
    uncompressData("zlib", data)

proc decompressLz4*(data: string): string =
    uncompressData("lz4", data)

proc decompressZstd*(data: string): string =
    uncompressData("zstd", data)

proc getxgzip*(ydbvar: YdbVar): string =
    uncompressData("gzip", getx(ydbvar))

proc getxzlib*(ydbvar: YdbVar): string =
    uncompressData("zlib", getx(ydbvar))

proc getxlz4*(ydbvar: YdbVar): string =
    uncompressData("lz4", getx(ydbvar))

proc getxzstd*(ydbvar: YdbVar): string =
    uncompressData("zstd", getx(ydbvar))

proc ydbRead(node: NimNode): NimNode =
    ## `^Global(..)` / `@var` -> `Get ^Global(..)` / `Get @var`
    var spec = parseSingleVar(node)
    let (apiName, _) = getApiName("get", spec)
    newCall(ident(apiName), buildVar(spec))

proc getRead(node: NimNode): NimNode =
    ## The emitted read for `node` (read + value ops), or nil when `node` is
    ## not something `Get` can read.
    var node = node
    while node.kind == nnkPar and node.len == 1:
        node = node[0]
    var base: NimNode
    var ops: seq[NimNode]
    if splitValueOps(node, base, ops, anyBase = true):
        return applyValueOps(ydbRead(base), ops)
    if isReadBase(node):
        return ydbRead(node)
    nil

proc getLeftmost(node: NimNode): NimNode =
    ## `Get` applies to the leftmost operand of a compound expression. Nim's
    ## command syntax parses `Get ^X.int == 2` as `Get(^X.int == 2)`, so the
    ## read is emitted for `^X.int` and the comparison stays normal Nim code
    ## (`toInt(getx(..)) == 2`). Same for `Get ^X.int + 1`, `Get ^X.len > 3`.
    if node.kind == nnkInfix and node.len == 3:
        let left = getLeftmost(node[1])
        if left != nil:
            return newTree(nnkInfix, node[0], left, node[2])
        return nil
    getRead(node)

macro Get*(body: untyped): untyped =
    # `Get ^gbl(1).len`, `Get ^gbl(1)[0..10]`, `Get local(1).int`,
    # `Get ^X.int == 2` (command form binds to the leftmost operand)
    let value = getLeftmost(body)
    if value != nil:
        return value
    result = ydbRead(body)


#================
# Killnode
#================
proc killnodex*(ydbvars: seq[YdbVar]) =
    for ydbvar in ydbvars:
        ydb_delete(keyOfResolved(ydbvar, true), YDB_DEL_NODE)

proc killnodex*(ydbvar: YdbVar) =
    ydb_delete(keyOfResolved(ydbvar, true), YDB_DEL_NODE)

macro Killnode*(body: untyped): untyped =
    newCall(ident"killnodex", buildVars(parseStmts(body)))


#================
# Kill
#================
proc killx*(ydbvars: seq[YdbVar]) =
    for ydbvar in ydbvars:
        ydb_delete(keyOfResolved(ydbvar, true), YDB_DEL_TREE)

proc killx*(ydbvar: YdbVar) =
    ydb_delete(keyOfResolved(ydbvar, true), YDB_DEL_TREE)

macro Kill*(body: untyped): untyped =
    newCall(ident"killx", buildVars(parseStmts(body)))


#================
# Delexcl
#================
proc delexclx*(ydbvars: seq[YdbVar]) =
    var names = newSeqOfCap[string](ydbvars.len)
    for ydbvar in ydbvars:
        names.add(resolvedName(ydbvar))
    ydb_delete_excl(names)

proc delexclx*(ydbvar: YdbVar) =
    ydb_delete_excl(@[resolvedName(ydbvar)])

macro Delexcl*(body: untyped): untyped =
    newCall(ident"delexclx", buildVars(parseStmts(body)))


#================
# Increment
#================
proc incrementx*(ydbvar: YdbVar): int =
    let inc = if ydbvar.value.len == 0: 1 else: parseFastInt(ydbvar.value)
    ydb_increment(keyOfResolved(ydbvar, false), inc)

macro Increment*(body: untyped): untyped =
    newCall(ident"incrementx", buildVar(parseSingleVar(body)))


#================
# Lockdecr
#================
proc lockdecrx(timeout: int, ydbvars: seq[YdbVar]) =
    # Decrement Lock count for variable
    for ydbvar in ydbvars:
        ydb_lock_decr(keyOfResolved(ydbvar, true))

proc lockincrx(timeout: int, ydbvars: seq[YdbVar]) =
    # Increment Lock count for variable(s)
    for ydbvar in ydbvars:
        ydb_lock_incr(timeout, keyOfResolved(ydbvar, true))


#================
# Lock
#================
proc lockx*(initialTimeout: int, ydbvars: seq[YdbVar]) =
    var timeout = initialTimeout
    var vars: seq[Subscripts]
    var incvars: seq[YdbVar]
    var decvars: seq[YdbVar]

    template handleVar(v: YdbVar) =
        # `Lock:` block with `timeout = 0.002` on its own line
        if v.name == TIMEOUT and v.value != "":
            timeout = getTimeout(v.value)
        elif v.prefix.len > 0 and v.prefix[0] in {'+', '-'}:
            if v.prefix[0] == '+': incvars.add(v)
            else: decvars.add(v)
        else:
            var subs: seq[string]
            subs.add(v.name)
            for sub in v.subscripts:
                subs.add(sub)
            if subs.len == 1: subs.add("") # Lock only on variable add empty subscripts
            vars.add(subs)

    # create seq of subscripts for each var
    # @[@["^XXX", ""], @["^GBL", "2"], @["^GBL", "2", "3"], @["^GBL", "2", "3", "abc"]]
    for ydbvar in ydbvars:
        if needsNormalization(ydbvar):
            let v = resolveVarPrefix(ydbvar)
            handleVar(v)
        else:
            handleVar(ydbvar)

    # set locks, or release all
    if vars.len > 0 or (vars.len == 0 and incvars.len == 0 and decvars.len == 0):
        ydb_lock(timeout, vars)

    # Increment / Decrement locks?
    if incvars.len > 0:
        lockincrx(timeout, incvars)
    if decvars.len > 0:
        lockdecrx(timeout, decvars)

proc lockx*(initialTimeout: int, ydbvar: YdbVar) =
    # single variable: no seq of YdbVar is built for the common case
    lockx(initialTimeout, @[ydbvar])

macro Lock*(body: untyped): untyped =
    let b = parseStmts(body)
    # `timeout=..` is an attribute of the last entry, not a lock variable; it is
    # passed as a plain int argument.
    var timeoutArg: NimNode = newLit(YDB_LOCK_TIMEOUT)
    if b.vars.len > 1 and b.vars[^1].isAttr and b.vars[^1].name.strVal == TIMEOUT:
        timeoutArg = newCall(bindSym"getTimeout", b.vars[^1].value)
    newCall(ident"lockx", timeoutArg, buildVars(b))


#================
# Set:
#================
proc setx*(ydbvars: seq[YdbVar]) =
    for ydbvar in ydbvars:
        ydb_set(keyOfResolved(ydbvar, true), ydbvar.value)

proc setx*(ydbvar: YdbVar) =
    ydb_set(keyOfResolved(ydbvar, true), ydbvar.value)

macro Set*(body: untyped): untyped =
    # Set MUST be used in the form 'Set: <varname> = <value>'
    # The Nim compiler will not allow 'Set <varname> = <value>'
    newCall(ident"setx", buildVars(parseStmts(body)))

# ==========================================================
# ydb: block - `^Global(subscripts)` / `@indirection` without Get/Set
# ==========================================================
# Inside a `ydb:` block the `^Global(...)` and `@var` syntax is rewritten at
# compile time:
#
#   ydb:
#     ^Customer(4711, "name") = "Lothar"      # -> Set: ^Customer(4711,"name") = ...
#     echo ^Customer(4711, "name")            # -> echo Get ^Customer(4711,"name")
#     let name = ^Customer(4711, "name")      # -> let name = Get ^Customer(...)
#     let g = "^Customer(4711, name)"
#     @g = "Lothar"                           # -> Set: @g = "Lothar"
#     echo @g                                 # -> echo Get @g
#
# Why a block is needed: `^Customer(...) = v` parses fine
# (nnkAsgn(nnkPrefix("^", Call(...)), v)), but Nim has no user definable
# assignment operator, so a plain statement can never be re-routed. An
# `untyped` macro argument is never semchecked, so the rewrite happens before
# the compiler complains about the assignment target.

const
  YDB_DSL_MACROS = ["Get", "Set", "Kill", "Killnode", "Delexcl", "Data",
                    "Increment", "Lock", "Query", "QueryItr", "Order",
                    "OrderItr"]
  # `^` = global, `@` = indirection (the name is resolved at runtime)
  YDB_PREFIXES = ["^", "^%", INDIRECTION]

func isYdbWrite(node: NimNode): bool {.inline.} =
    ## `^Global(..) = value`, `@var = value`, `@var(..) = value`
    if node.kind != nnkAsgn: return false
    let lhs = node[0]
    if lhs.kind == nnkPrefix and lhs.len == 2 and
        lhs[0].kind in {nnkIdent, nnkSym} and lhs[0].strVal in YDB_PREFIXES:
        return true
    # `@var(subscripts) = value` parses as Asgn(Call(Prefix(@, var), ..), ..)
    lhs.kind == nnkCall and lhs.len > 0 and lhs[0].kind == nnkPrefix and
        lhs[0].len == 2 and lhs[0][0].kind in {nnkIdent, nnkSym} and
        lhs[0][0].strVal == INDIRECTION

proc rewriteYdb(node: NimNode): NimNode

proc ydbWrite(node: NimNode): NimNode =
    ## `^Global(..) = value` / `@var = value` -> `Set: ...`
    var b: VarBuilder
    b.parseVar(node[0])                                        # lhs
    b.cur.value = newCall(ident"$", rewriteYdb(node[1]))       # rhs (may read too)
    b.flush()
    newCall(ident"setx", buildVars(b))

proc rewriteYdb(node: NimNode): NimNode =
    ## Recursively replaces `^Global(..)` reads/writes in an expression tree.
    if isYdbReadExpr(node):
        return ydbRead(node)
    if isYdbWrite(node):
        return ydbWrite(node)
    # `^gbl(..).len` / `^gbl(..)[0..10]` / `@var.len`: ordinary operations on
    # the fetched value, not DSL postfixes -> `len(Get ^gbl(..))`,
    # `(Get ^gbl(..))[0..10]`
    var base: NimNode
    var ops: seq[NimNode]
    if splitValueOps(node, base, ops):
        return applyValueOps(ydbRead(base), ops)
    # leave `Kill ^GBL(..)`, `Get ^GBL(..)`, ... to their own macros
    if node.kind in {nnkCall, nnkCommand} and node.len > 0 and
            node[0].kind in {nnkIdent, nnkSym} and
            node[0].strVal in YDB_DSL_MACROS:
        return node
    if node.len == 0:
        return node
    result = copyNimNode(node)
    for child in node:
        result.add(rewriteYdb(child))

macro ydb*(body: untyped): untyped =
    ## Statement block that allows `^Global(subscripts)` and `@indirection` as a
    ## value and as the target of `=`, instead of writing `Get ..` / `Set: ...`.
    result = rewriteYdb(body)

# --------------------
# Subscript ranges (`from -> to`)
# --------------------
# `^G(k, "F" -> "H")` walks the subscripts of level `k` from "F" up to "H".
# Both bounds are inclusive. Instead of comparing keys with Nim's string order
# (which would disagree with YottaDB for canonical numbers), the first subscript
# *beyond* the range end is looked up once and the walk stops when that key comes
# up. A longer key sorts after its prefix, so a range over prefixes uses the next
# prefix as end: `"F" -> "H"` covers all keys starting with F and G.

func rangeLevel(v: YdbVar): int {.inline.} =
  ## Index of the range subscript = the traversed level.
  if v.hasRange and v.subscripts.len > 0: v.subscripts.high else: 0

func rangeStart(v: YdbVar; reverse: static bool): string {.inline.} =
  ## Key the walk starts at; a backwards walk starts at the upper bound.
  if reverse: v.rangeHigh else: v.rangeLow

proc rangeStopAt(v: YdbVar; reverse: static bool): string =
  ## First existing subscript beyond the range end, "" when there is no range or
  ## the end bound is the last key of the level.
  if not v.hasRange or v.subscripts.len == 0: return ""
  var probe = initYdbKey(v.name, v.subscripts)
  probe.setSub(v.subscripts.high, (if reverse: v.rangeLow else: v.rangeHigh))
  var nxt: string
  let rc = when reverse: ydb_subscript_previous(probe, nxt)
           else: ydb_subscript_next(probe, nxt)
  if rc == YDB_OK: nxt else: ""

# --------------------
# Regular expression filters (`rx".."`)
# --------------------
# `^G(k, rx"^F")` walks the children of `^G(k)` and keeps the keys matching the
# pattern. The expression is compiled once per traversal, the keys are matched in
# Nim - YottaDB itself has no regular expressions.

func filterLevel(v: YdbVar): int {.inline.} =
  ## Subscript level the range and the `rx".."` filter apply to; the macros
  ## resolve it at compile time (it depends on whether a subscript is a start
  ## point or addresses a node).
  if v.hasFilter: v.filterLevel else: rangeLevel(v)

# --------------------
# Traversal engine (shared by `Query`/`Order` and their iterators)
# --------------------
# `Query`/`QueryItr` walk *nodes* (`ydb_node_next`/`_previous`), `Order`/
# `OrderItr` walk the subscripts of a single level (`ydb_subscript_next`/
# `_previous`). Both need the same scaffolding: a start key taken from a
# `from -> to` range, a stop key that ends the walk right after the range, and
# an `rx".."` filter that rejects keys. `Walker` owns that state, `stepNode`
# and `stepSub` perform one step and absorb the range/filter bookkeeping.

type
  WalkMode = enum
    wmNode,       ## `ydb_node_next` / `ydb_node_previous`
    wmSubscript   ## `ydb_subscript_next` / `ydb_subscript_previous`

  Walker = object
    cur: YdbKey              ## cursor: `ydb_*_next` advances it in place
    level: int               ## level the range and the `rx".."` filter apply to
    stopAt: string           ## first key beyond the range, "" = no range end
    nextSub: string          ## subscript found by the last `stepSub`
    matcher: regexlib.Regex2
    hasRange: bool
    hasFilter: bool
    started: bool

proc initWalker(w: var Walker; ydbvar: YdbVar; mode: static WalkMode;
                reverse: static bool) =
  ## Position `w.cur` at the start key of the walk.
  ## Takes `w` by `var` on purpose: returning a `Walker` by value would copy the
  ## embedded `YdbKey` (and rebuild its 31 subscript buffers) on every call.
  let v = resolveVar(ydbvar)
  w.cur = initYdbKey(v.name, v.subscripts)
  w.level =
    when mode == wmNode: filterLevel(v)
    else: rangeLevel(v)
  w.hasRange = v.hasRange
  w.hasFilter = v.hasFilter
  w.stopAt = rangeStopAt(v, reverse)
  if v.hasFilter: w.matcher = regexlib.re2(v.pattern)
  if v.hasRange:
    w.cur.setSub(w.level, rangeStart(v, reverse))
  elif mode == wmSubscript and v.autoChildren and ydb_data(w.cur) >= 10:
    # The literal subscript addresses a node: walk its children. A key without
    # children stays the start point of the level (`$ORDER` semantics).
    w.cur.addSub(EMPTY_STRING)

proc pastRangeEnd(w: var Walker): bool {.inline.} =
  ## Cursor left the `from -> to` range (node walk).
  w.hasRange and w.cur.nsubs > w.level and w.cur.subscript(w.level) == w.stopAt

proc nodeFiltered(w: var Walker): bool {.inline.} =
  ## Cursor key rejected by the `rx".."` filter (node walk).
  w.hasFilter and w.cur.nsubs > w.level and
    not regexlib.contains(w.cur.subscript(w.level), w.matcher)

proc stepNode(w: var Walker; reverse: static bool): int =
  ## Advance to the next node, skipping nodes outside the range and nodes the
  ## filter rejects.
  template rawStep(): int =
    # A range includes its start key, which `ydb_node_next` would skip.
    if w.hasRange and not w.started:
      w.started = true
      if ydb_data(w.cur) mod 10 == 1: YDB_OK
      else: (when reverse: ydb_node_previous(w.cur) else: ydb_node_next(w.cur))
    else:
      (when reverse: ydb_node_previous(w.cur) else: ydb_node_next(w.cur))
  result = rawStep()
  while result == YDB_OK and (pastRangeEnd(w) or nodeFiltered(w)):
    if pastRangeEnd(w):
      result = YDB_ERR_NODEEND
      break
    result = rawStep()

proc stepSub(w: var Walker; reverse: static bool): int =
  ## Advance to the next subscript of the walked level, stopping at the range
  ## end and skipping keys the filter rejects.
  template rawStep(): int =
    # A range includes its start key, which `$ORDER` would skip.
    if w.hasRange and not w.started:
      w.started = true
      if ydb_data(w.cur) != 0:
        w.nextSub = w.cur.subscript(w.level)
        YDB_OK
      else:
        (when reverse: ydb_subscript_previous(w.cur, w.nextSub)
         else: ydb_subscript_next(w.cur, w.nextSub))
    else:
      (when reverse: ydb_subscript_previous(w.cur, w.nextSub)
       else: ydb_subscript_next(w.cur, w.nextSub))
  result = rawStep()
  while result == YDB_OK and
      ((w.hasRange and w.nextSub == w.stopAt) or
       (w.hasFilter and not regexlib.contains(w.nextSub, w.matcher))):
    if w.hasRange and w.nextSub == w.stopAt:
      result = YDB_ERR_NODEEND
      break
    result = rawStep()


# --------------------
# Iterators (`QueryItr`, `OrderItr`)
# --------------------
template current(w: var Walker; mode: static WalkMode): string =
  ## What one step yields by default: the full key of the node for a node walk
  ## (`Query`), the next subscript of the level for a subscript walk (`Order`).
  when mode == wmNode: keysToString(w.cur) else: w.nextSub

template walkItr(mode: static WalkMode; reverse: static bool; ydbvar: YdbVar;
                 body: untyped) =
  ## Iterate `ydbvar`: node walk (`QueryItr`) or subscript walk (`OrderItr`).
  ## `w.cur` is the key of the current position, `w.nextSub` the subscript the
  ## last step found.
  var w {.inject.}: Walker
  initWalker(w, ydbvar, mode, reverse)
  template step(): int =
    when mode == wmNode: stepNode(w, reverse) else: stepSub(w, reverse)
  var rc = step()
  while rc == YDB_OK:
    body
    rc = step()

# returns ^global(key,..)
iterator QueryItrx*(reverse: static bool, ydbvar: YdbVar): string =
  walkItr(wmNode, reverse, ydbvar):
    yield current(w, wmNode)

# returns @["1"], @["2"], ...
iterator QueryItrxKEYS*(reverse: static bool, ydbvar: YdbVar): seq[string] =
  walkItr(wmNode, reverse, ydbvar):
    yield w.cur.toSeq()

iterator QueryItrxKV*(reverse: static bool, ydbvar: YdbVar): (string, string) =
  walkItr(wmNode, reverse, ydbvar):
    yield(current(w, wmNode), ydb_get(w.cur))

iterator QueryItrxSV*(reverse: static bool, ydbvar: YdbVar): (seq[string], string) =
  walkItr(wmNode, reverse, ydbvar):
    yield (w.cur.toSeq(), ydb_get(w.cur))

iterator QueryItrxVAL*(reverse: static bool, ydbvar: YdbVar): string =
  walkItr(wmNode, reverse, ydbvar):
    yield ydb_get(w.cur)

iterator QueryItrxCOUNT*(reverse: static bool, ydbvar: YdbVar): int =
  var cnt = 0
  walkItr(wmNode, reverse, ydbvar):
    inc cnt
  yield cnt


# --------------------
# Order Iterators
# --------------------
# `OrderItr` yields the next *subscript* of the walked level (`$ORDER`);
# `OrderItr.key` yields the full subscripted key instead.
iterator OrderItrx*(reverse: static bool, ydbvar: YdbVar): string =
  walkItr(wmSubscript, reverse, ydbvar):
    yield current(w, wmSubscript)

iterator OrderItrxKEYS*(reverse: static bool, ydbvar: YdbVar): seq[string] =
  walkItr(wmSubscript, reverse, ydbvar):
    yield w.cur.toSeq()

iterator OrderItrxVAL*(reverse: static bool, ydbvar: YdbVar): string =
  walkItr(wmSubscript, reverse, ydbvar):
    yield ydb_get(w.cur)

iterator OrderItrxKV*(reverse: static bool, ydbvar: YdbVar): (string, string) =
  walkItr(wmSubscript, reverse, ydbvar):
    yield (current(w, wmSubscript), ydb_get(w.cur))

iterator OrderItrxSV*(reverse: static bool, ydbvar: YdbVar): (seq[string], string) =
  walkItr(wmSubscript, reverse, ydbvar):
    yield (w.cur.toSeq(), ydb_get(w.cur))

iterator OrderItrxKEY*(reverse: static bool, ydbvar: YdbVar): string =
  walkItr(wmSubscript, reverse, ydbvar):
    yield keysToString(w.cur)

iterator OrderItrxCOUNT*(reverse: static bool, ydbvar: YdbVar): int =
  var cnt = 0
  walkItr(wmSubscript, reverse, ydbvar):
    inc cnt
  yield cnt


# ----------------------------------
# Query template and procs
# ---------------------------------- 
# ----------------------------------
# One-shot traversals (`Queryx*`, `Orderx*`)
# ----------------------------------
proc walk[T](qt: static QueryType; mode: static WalkMode; ydbvar: YdbVar;
             reverse: static bool): T =
  ## First result (or count) of one traversal - the body behind the `Queryx*`
  ## and `Orderx*` procs. `qt` selects what is returned, `mode` whether nodes
  ## (`Query`) or the subscripts of one level (`Order`) are walked.
  var w: Walker
  initWalker(w, ydbvar, mode, reverse)
  template step(): int =
    when mode == wmNode: stepNode(w, reverse) else: stepSub(w, reverse)
  when qt == qtNext:
    if step() == YDB_OK: current(w, mode)
    else: EMPTY_STRING
  elif qt == qtCount:
    while step() == YDB_OK:
      inc result
    result
  elif qt == qtKeys:
    if step() == YDB_OK: w.cur.toSeq()
    else: EMPTY_KEYS
  elif qt == qtKey:
    if step() == YDB_OK: keysToString(w.cur)
    else: EMPTY_STRING
  elif qt == qtValue:
    if step() == YDB_OK: ydb_get(w.cur)
    else: EMPTY_STRING
  elif qt == qtKv:
    if step() == YDB_OK: (current(w, mode), ydb_get(w.cur))
    else: (EMPTY_STRING, EMPTY_STRING)
  else:
    default(T)

#================
# Query:
#================
proc Queryx*(isReverse: static bool, ydbvar: YdbVar): string =
  walk[string](qtNext, wmNode, ydbvar, isReverse)

proc QueryxKEYS*(isReverse: static bool, ydbvar: YdbVar): seq[string] =
  walk[seq[string]](qtKeys, wmNode, ydbvar, isReverse)

proc QueryxKV*(isReverse: static bool, ydbvar: YdbVar): (string, string) =
  walk[(string, string)](qtKv, wmNode, ydbvar, isReverse)

proc QueryxVAL*(isReverse: static bool, ydbvar: YdbVar): string =
  walk[string](qtValue, wmNode, ydbvar, isReverse)

proc QueryxCOUNT*(isReverse: static bool, ydbvar: YdbVar): int =
  walk[int](qtCount, wmNode, ydbvar, isReverse)

# ----------------------------------------
# Traversal macros (`Order`, `Query`, ...)
# ----------------------------------------
func isLiteralSubscript(node: NimNode): bool =
    ## `true` for a subscript written as a literal in the DSL: `"M"`, `4711`,
    ## `1.5`. Numbers arrive as `$(4711)` from `addSub`, variables and
    ## other expressions stay calls/idents.
    case node.kind
    of nnkStrLit, nnkRStrLit, nnkIntLit, nnkFloatLit, nnkCharLit:
        true
    of nnkCall:
        node.len == 2 and node[0].kind in {nnkIdent, nnkSym} and
            node[0].strVal == "$" and
            node[1].kind in {nnkStrLit, nnkRStrLit, nnkIntLit, nnkFloatLit, nnkCharLit}
    else:
        false

func subscriptList(ydbvar: NimNode): NimNode =
    ## The `@[..]` subscript list of a `YdbVar(...)` object constructor.
    if ydbvar.kind != nnkObjConstr: return nil
    for i in 0 ..< ydbvar.len:
        if ydbvar[i].kind == nnkExprColonExpr and ydbvar[i][0].strVal == "subscripts":
            return ydbvar[i][1][1]
    nil

func isRangeNode(node: NimNode): bool {.inline.} =
    ## A `from -> to` (or `from .. to`) range in subscript position.
    node.kind == nnkInfix and node.len == 3 and
        node[0].kind in {nnkIdent, nnkSym} and node[0].strVal in ["->", ".."]

proc stripRange(node: NimNode; lastChild: bool; fromN, toN: var NimNode): NimNode =
    ## Replace a `from -> to` subscript with its start key and report the bounds
    ## through `fromN`/`toN` (both stay nil when there is no range).
    if isRangeNode(node):
        if not lastChild:
            error("a `from -> to` range must be the last (walked) subscript: " &
                  repr(node), node)
        fromN = node[1]
        toN = node[2]
        return node[1]
    if node.len == 0: return node
    var children = newSeq[NimNode](node.len)
    var changed = false
    for i in 0 ..< node.len:
        children[i] = stripRange(node[i], i == node.len - 1, fromN, toN)
        if children[i] != node[i]: changed = true
    if not changed: return node
    result = copyNimNode(node)
    for c in children: result.add(c)

func rangeBound(node: NimNode): NimNode =
    ## A range bound or pattern as runtime string: literals stay, else `$`.
    if node.kind in {nnkStrLit, nnkRStrLit, nnkTripleStrLit}: node
    else: newCall(ident"$", node)

proc withRange(ydbvar, fromN, toN: NimNode): NimNode =
    ## Attach the range bounds to the `YdbVar(...)` constructor.
    result = ydbvar
    result.add(newTree(nnkExprColonExpr, ident"hasRange", newLit(true)))
    result.add(newTree(nnkExprColonExpr, ident"rangeLow", rangeBound(fromN)))
    result.add(newTree(nnkExprColonExpr, ident"rangeHigh", rangeBound(toN)))

func isFilterNode(node: NimNode): bool {.inline.} =
    ## A regular-expression subscript filter: `rx"^F"` (or `rex"^F"`). A custom
    ## string literal parses as `nnkCallStrLit`, a plain call as `nnkCall`.
    node.kind in {nnkCall, nnkCommand, nnkCallStrLit} and node.len == 2 and
        node[0].kind in {nnkIdent, nnkSym} and node[0].strVal in ["rx", "rex"]

proc stripFilter(node: NimNode; patternN: var NimNode): NimNode =
    ## Remove an `rx".."` subscript and report the pattern through `patternN`
    ## (nil when there is no filter). The filter belongs to the walked level, so
    ## it must be the last subscript - or the one before a `from -> to` range.
    if node.len == 0: return node
    var children: seq[NimNode]
    var changed = false
    for i in 0 ..< node.len:
        let child = node[i]
        if isFilterNode(child):
            if patternN != nil:
                error("only one `rx\"..\"` filter per traversal is supported", child)
            if i < node.len - 2 or (i == node.len - 2 and not isRangeNode(node[^1])):
                error("`rx\"..\"` must be the last subscript, or the one before a " &
                      "`from -> to` range", child)
            patternN = child[1]
            changed = true
            continue
        children.add(stripFilter(child, patternN))
        if children[^1] != child: changed = true
    if not changed: return node
    result = copyNimNode(node)
    for c in children: result.add(c)

proc withFilter(ydbvar, patternN: NimNode; level: int): NimNode =
    ## Attach an `rx".."` filter to the `YdbVar(...)` constructor.
    result = ydbvar
    result.add(newTree(nnkExprColonExpr, ident"hasFilter", newLit(true)))
    result.add(newTree(nnkExprColonExpr, ident"pattern", rangeBound(patternN)))
    result.add(newTree(nnkExprColonExpr, ident"filterLevel", newLit(level)))

func filterLevelOf(ydbvar: NimNode; hasRange: bool): int =
    ## The level an `rx".."` filter applies to, i.e. the level the traversal
    ## walks: the range level, the level of a trailing start point (a literal,
    ## including `""`), or one level below an addressed node.
    let subs = subscriptList(ydbvar)
    if subs == nil or subs.len == 0: return 0
    if hasRange or isLiteralSubscript(subs[^1]): subs.len - 1
    else: subs.len

proc withAutoChildren(ydbvar: NimNode): NimNode =
    ## Let the iterator decide at runtime whether the literal subscript addresses
    ## a node (children are walked) or a key of the level (start point).
    result = ydbvar
    result.add(newTree(nnkExprColonExpr, ident"autoChildren", newLit(true)))

func isEmptyLiteral(node: NimNode): bool {.inline.} =
    ## `""` as a subscript: an explicit request for the children of the node.
    node.kind == nnkStrLit and node.strVal.len == 0

proc traversalCall(body: NimNode; basename: string;
                   implicitChildLevel = false): NimNode =
    ## Shared implementation of `Order`, `Query`, `OrderItr` and `QueryItr`.
    ##
    ## `^G(k, "F" -> "H")` passes the range bounds along in the `YdbVar`, an
    ## `rx"^F"` subscript its pattern; the runtime templates bound and filter
    ## the walk. `implicitChildLevel` (iterator forms) makes a variable subscript
    ## address the node whose children are walked, unless a range already marks
    ## the level that is walked.
    var fromN, toN, patternN: NimNode
    var spec = parseSingleVar(stripRange(stripFilter(body, patternN), true, fromN, toN))
    let (apiName, reverse) = getApiName(basename, spec)
    var ydbvar = buildVar(spec)
    if fromN != nil:
        ydbvar = withRange(ydbvar, fromN, toN)
    elif implicitChildLevel:
        # A subscript that comes from a variable/expression addresses a node, so
        # its children are iterated (implicit trailing ""). A literal sub script
        # may address a node as well (`OrderItr ^City("DEU")` -> the cities of
        # DEU) - that is decided at runtime from the node's descendants; a key
        # without children stays the start point of the level:
        #   OrderItr ^GEO              -> first level, from the beginning
        #   OrderItr ^GEO("U")         -> first level, after "U" (no such node)
        #   OrderItr ^GEO(country)     -> children of ^GEO(country)
        #   OrderItr ^GEO("DEU")       -> children of ^GEO("DEU")
        #   OrderItr ^GEO(country,"M") -> children of ^GEO(country) after "M"
        let subs = subscriptList(ydbvar)
        if subs != nil and subs.len > 0:
            if not isLiteralSubscript(subs[^1]):
                subs.add(newLit(EMPTY_STRING))
            elif not isEmptyLiteral(subs[^1]):
                ydbvar = withAutoChildren(ydbvar)
    if patternN != nil:
        ydbvar = withFilter(ydbvar, patternN, filterLevelOf(ydbvar, fromN != nil))
    newCall(ident(apiName), newLit(reverse), ydbvar)

template rx*(pattern: static string): string =
    ## Marks a subscript as a regular-expression filter in a traversal:
    ##
    ## .. code-block:: nim
    ##   for city in OrderItr ^City(country, rx"^Fa"):
    ##     echo city
    ##   for city in OrderItr ^City(country, "F" -> "H", rx"a$"):
    ##     echo city
    ##
    ## The pattern is compiled once per traversal (`regex` package) and matched
    ## in Nim while the tree is walked.
    pattern

macro Query*(body: untyped): untyped =
    traversalCall(body, "Query")

macro QueryItr*(body: untyped): untyped =
    traversalCall(body, "QueryItr")


#================
# Order:
#================
proc Orderx*(isReverse: static bool, ydbvar: YdbVar): string =
  walk[string](qtNext, wmSubscript, ydbvar, isReverse)

proc OrderxKEY*(isReverse: static bool, ydbvar: YdbVar): string =
  walk[string](qtKey, wmSubscript, ydbvar, isReverse)

proc OrderxKEYS*(isReverse: static bool, ydbvar: YdbVar): seq[string] =
  walk[seq[string]](qtKeys, wmSubscript, ydbvar, isReverse)

proc OrderxKV*(isReverse: static bool, ydbvar: YdbVar): (string, string) =
  walk[(string, string)](qtKv, wmSubscript, ydbvar, isReverse)

proc OrderxVAL*(isReverse: static bool, ydbvar: YdbVar): string =
  walk[string](qtValue, wmSubscript, ydbvar, isReverse)

proc OrderxCOUNT*(isReverse: static bool, ydbvar: YdbVar): int =
  walk[int](qtCount, wmSubscript, ydbvar, isReverse)

macro Order*(body: untyped): untyped =
    traversalCall(body, "Order")

macro OrderItr*(body: untyped): untyped =
    traversalCall(body, "OrderItr", implicitChildLevel = true)


#================
# CallM:
#================
proc setupCTX(node: JsonNode, subs: var seq[string]) =
  ## Write the JSON document below `^CTX(subs...)` for the M call-in routine.
  ## `subs` is the path of the current node and is restored after every step.
  case node.kind
  of JObject:
    for key, value in node.pairs:
      subs.add(key)
      setupCTX(value, subs)
      subs.setLen(subs.len - 1)
  of JArray:
    for item in node.elems:
      setupCTX(item, subs)
  else:
    let value =
      case node.kind
      of JString: node.getStr()
      of JInt: $node.getInt()
      of JFloat: $node.getFloat()
      of JBool: $node.getBool()
      else: raise newException(YdbError, "CallM: unsupported JSON value " & $node.kind)
    ydb_set(keyOf("CTX", subs), value)

proc callmx*(args: varargs[string]): string =
    var ctxKey = initYdbKey("CTX")
    ydb_delete(ctxKey, YDB_DEL_NODE)

    if args.len == 2 and args[1].len > 1 and args[1][0] == '{' and args[1][^1] == '}': # Try to parse Json
        # JSON passed
        var subs: seq[string]
        setupCTX(parseJson(args[1]), subs)
        # call the callin interface, The RESULT local variable can be readout with Get LOCAL(,,)
    elif args.len == 2:
        # Single argument
        ydb_set(ctxKey, args[1])
    else:
        # Multiple arguments
        for i in 1..<args.len:
            ctxKey.setSub(0, $i)
            ydb_set(ctxKey, args[i])

    ydb_ci(args[0])
    var resultKey = initYdbKey("RESULT")
    result = ydb_get(resultKey)


macro CallM*(body: untyped): untyped =
    ## `CallM: routine(arg, ...)` - the routine name and the arguments as strings.
    ## A `CallM:` block always arrives as a one statement `StmtList`.
    var call = body
    if call.kind == nnkStmtList and call.len == 1: call = call[0]
    if call.kind notin {nnkCall, nnkCommand} or call.len == 0 or
        call[0].kind notin {nnkIdent, nnkSym}:
      error("CallM expects 'CallM: routine(arg, ...)'", body)
    var args: seq[NimNode]
    args.add(newLit(call[0].strVal))
    for i in 1 ..< call.len:
        args.add(newCall(ident"$", call[i]))
    newCall(ident"callmx", args)


# --------------------------------
# Transaction Macros
# --------------------------------
proc forbidRedeclare(body: NimNode; names: openArray[string]) =
  for n in body:
    if n.kind in {nnkVarSection, nnkLetSection}:
      for def in n:
        let ident = $def[0]
        if ident in names:
          error("Illegal redeclaration of injected symbol '" & ident & "'", def)
    forbidRedeclare(n, names)

# ---------------------------------------------------------------------------------------------------

macro transactionImpl(param: untyped, body: untyped): untyped =
  let isMT = when compileOption("threads"): true else: false
  let fn = genSym(nskProc, "tx")
  let tpParam = genSym(nskVar, "tpParam")

  # Symbols visible inside body
  let forbidden =
    if isMT:
      @["tptoken", "param", "errstr"]
    else:
      @["param"]

  forbidRedeclare(body, forbidden)

  if isMT:
    result = quote do:
      proc `fn`(
        tptoken {.inject.}: uint64,
        errstr  {.inject.}: ptr struct_ydb_buffer_t,
        param   {.inject.}: pointer
      ): cint {.cdecl, gcsafe, raises: [].} =
        TPTOKEN = tptoken
        try:
            `body`
            TPTOKEN = 0
        except:
            if getCurrentException() of TpRestart:
                discard
            else: 
                echo "TPTOKEN=", TPTOKEN, " Exception in transaction:", getCurrentExceptionMsg()
            
            try:
                let restarted = block:
                    var restartKey = initYdbKey("$TRESTART")
                    parseFastInt(ydb_get(restartKey)) # How many times the proc was called from yottadb
                if restarted >= MAX_RESTARTS: 
                    echo "Too many transaction restarts, Rolling back.", getCurrentExceptionMsg()
                    return YDB_TP_ROLLBACK
            except:
                echo "Exception while getting $TRESTART", getCurrentExceptionMsg()
                TPTOKEN = 0
                return YDB_TP_ROLLBACK
            
            return YDB_TP_RESTART

      block:
        # Keep the parameter alive for the whole transaction. Strings, ints and
        # pointers keep their usual meaning; any other value (e.g. an object)
        # is passed by address, so the callback reads it via
        # `cast[ptr T](param)`.
        var `tpParam` = `param`
        when (`tpParam` is string) or (`tpParam` is int) or (`tpParam` is pointer):
          ydb_tp_mt(`fn`, `tpParam`)
        else:
          ydb_tp_mt(`fn`, cast[pointer](addr `tpParam`))
  else:
    result = quote do:
      proc `fn`(param {.inject.}: pointer): cint {.cdecl, raises: [].} =
        TPTOKEN = 0
        try:
            `body`
        except:
            if getCurrentException() of TpRestart: 
                discard
            else: 
                echo "Exception in transaction:", getCurrentExceptionMsg()
            
            try:
                let restarted = block:
                    var restartKey = initYdbKey("$TRESTART")
                    parseFastInt(ydb_get(restartKey)) # How many times the proc was called from yottadb
                if restarted >= MAX_RESTARTS: 
                    echo "Too many transaction restarts, Rolling back.", getCurrentExceptionMsg()
                    return YDB_TP_ROLLBACK
            except:
                echo "Exception while getting $TRESTART", getCurrentExceptionMsg()
                return YDB_TP_ROLLBACK
            return YDB_TP_RESTART

      block:
        # See the multi-threaded branch above: non-string/int/pointer values are
        # passed by address and stay alive for the duration of the call.
        var `tpParam` = `param`
        when (`tpParam` is string) or (`tpParam` is int) or (`tpParam` is pointer):
          ydb_tp(`fn`, `tpParam`)
        else:
          ydb_tp(`fn`, cast[pointer](addr `tpParam`))


template Transaction*(body: untyped): int =
  transactionImpl("", body)

template Transaction*(param: untyped, body: untyped): int =
  transactionImpl(param, body)


# --------------------------------
# Locks
# --------------------------------

template withlock*(body: untyped): untyped =
    ## Create a database Lock named ^LOCKS(int.high) while executing the body;
    ## the lock is released even when the body raises.
    Lock: {+^LOCKS(int.high)}
    try:
        body
    finally:
        Lock: {-^LOCKS(int.high)}

template withlock*(lockid: untyped, body: untyped): untyped =
    ## Create a database Lock named ^LOCKS(lockid) while executing the body;
    ## the lock is released even when the body raises.
    Lock: {+^LOCKS(lockid)}
    try:
        body
    finally:
        Lock: {-^LOCKS(lockid)}


template defineConvertTo(T: typedesc, procName, parseFunc: untyped) =
  ## Defines `proc to<Type>(s: string): T`, the range-checked conversion used by
  ## the DSL dot syntax: `Get ^gbl.int` becomes `toInt(getx(..))`.
  ## The procs are *not* named after the type on purpose: a `proc float(s: string)`
  ## would shadow the `float` type in every importing module, breaking
  ## `float(x)`, `float.high` and even `Table[int, ..]`.
  proc `procName`*(s: string): T =
    if s.len == 0: return default(T)
    let tmpvar = parseFunc(s)
    if tmpvar < low(T) or tmpvar > high(T):
      raise newException(RangeDefect, "Illegal number. Must be in range " & $low(T) & ".." & $high(T))
    else:
      # Convert, don't `cast`: the parser returns int/BiggestUInt/float, and
      # `cast[float32](3.1414)` would reinterpret the 8 double bytes instead of narrowing to float32.
      when T is bool:
        result = tmpvar
      else:
        result = T(tmpvar)

defineConvertTo(int, toInt, parseFastInt)
defineConvertTo(int8, toInt8, parseFastInt)
defineConvertTo(int16, toInt16, parseFastInt)
defineConvertTo(int32, toInt32, parseFastInt)
defineConvertTo(int64, toInt64, parseFastInt)
defineConvertTo(uint, toUint, parseUInt)
defineConvertTo(uint8, toUint8, parseUInt)
defineConvertTo(uint16, toUint16, parseUInt)
defineConvertTo(uint32, toUint32, parseUInt)
defineConvertTo(uint64, toUint64, parseUInt)
defineConvertTo(float, toFloat, parseFloat)
defineConvertTo(float64, toFloat64, parseFloat)
defineConvertTo(float32, toFloat32, parseFloat)
defineConvertTo(bool, toBool, parseFastBool)
