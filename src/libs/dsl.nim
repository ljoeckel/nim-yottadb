import macros
import std/strutils
import std/strformat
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
    VALUEMARK = "!"
    TYPEDESC = "†"
    DATAVAL = "∂"
    FIELDMARK = "|"
    DEFAULT="default"
    BY = "by"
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


proc getApiName(basename: string; args: var seq[NimNode]): (string, bool) =
  ## Compose the runtime proc name from the trailing `.postfix` pairs that
  ## `transform` appended as (`TYPEDESC`, `$postfix`), e.g. for
  ##   Get ^Seq(1).seqInt.gzip  ->  [.., "†", seqInt, "†", gzip]
  ## GZIP/ZLIB are collected into `secondArg` and appended last, so the
  ## compression postfix is position-independent (.seqInt.gzip == .gzip.seqInt).
  var reverse: bool
  var apiName = basename & "x"
  var secondArg: string

  # Scan from the end (outermost postfix first) and drop the consumed pairs with
  # a single `setLen`, instead of re-slicing the whole seq on every postfix.
  var i = args.high
  while i >= 2 and args[i-1].kind == nnkStrLit and args[i-1].strVal == TYPEDESC:
    let arg = args[i][1].strVal.toUpperAscii()
    case arg
    of KEY, KEYS, KV, SV, COUNT, VAL,
       SEQSTRING, SEQINT, SEQFLOAT, SEQBOOL:
      apiName.add(arg)
    of REVERSE:
      reverse = true
    of GZIP, ZLIB, LZ4, ZSTD:
      secondArg = arg
    else:
      raise newException(YdbError, fmt"Unsupported postfix '{arg}'")
    dec i, 2

  args.setLen(i + 1)
  if secondArg.len > 0:
    apiName.add(secondArg)
  (apiName, reverse)

# ----------------------------------------
# DSL postfix vs. regular value operations
# ----------------------------------------
# `.name` after a read is a DSL postfix only when it names a *known* postfix
# (`.int`, `.seqInt`, `.gzip`, ...). Anything else is an ordinary operation on
# the fetched value and is kept outside the fetch: `len(Get ^gbl(1))`,
# `(Get ^gbl(1))[0..10]`, `substr(Get ^gbl(1), 0, 2)`.

const
    POSTFIX_NAMES = [KEY, KEYS, KV, SV, COUNT, VAL,
                     SEQSTRING, SEQINT, SEQFLOAT, SEQBOOL,
                     REVERSE, GZIP, ZLIB, LZ4, ZSTD]

func isPostfixName(node: NimNode): bool =
    ## `.int` / `.seqInt` / `.gzip` / ...: an ident naming a known DSL postfix.
    if node.kind notin {nnkIdent, nnkSym}: return false
    let name = node.strVal.toUpperAscii()
    for postfix in POSTFIX_NAMES:
        if postfix == name: return true
    false

func isYdbPrefixNode(node: NimNode): bool {.inline.} =
    ## `^` (global) or `@` (indirection)
    node.kind in {nnkIdent, nnkSym} and
        (node.strVal == "^" or node.strVal == INDIRECTION)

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
template transformCallNode(node: NimNode) =
    case node.kind
    of nnkStrLit, nnkPrefix:  # "abc" / let id=4711; Get ^gbl($id)
        args.add(node)
    of nnkIdent, nnkInfix, nnkDotExpr, nnkIntLit, nnkFloatLit, nnkCharLit, nnkBracketExpr:
        args.add(newCall(ident"$", node))
    else:
        raise newException(Exception, "transformCallNode: node.kind:" & $node.kind & " not supported! node=" & repr(node))


func transform(node: NimNode, args: var seq[NimNode], attributes: seq[string] = @[]) =
    case node.kind
    of nnkTupleConstr:        
        for i in 0..<node.len:
            transform(node[i], args, attributes)
    of nnkCurly:
        for i in 0..<node.len:
            transform(node[i], args, attributes)
            args.add(newLit(FIELDMARK))
    of nnkPrefix:
        if node.len > 1 and node[1].kind == nnkBracket and node[0].strVal == INDIRECTION:
            # Ignore '@'  ^gbl(@["abc",4711])
            discard
        else:
          args.add(newLit(node[0].strVal))
        transform(node[1], args, attributes)
    of nnkIdent, nnkInfix:
        if args.len > 0 and (args[0].strVal == INDIRECTION or args[^1].strVal == INDIRECTION):
            args.add(node)
        else:
            args.add(newLit(node.strVal))
    of nnkCall:
        if node.len > 1 and node[0].kind == nnkPrefix and node[0][0].strVal == INDIRECTION: # Get @gbl("field") extend index
            for i in 0..<node.len:
                if node[i].kind == nnkPrefix:
                    if node[i][0].strVal == "$":
                        args.add(newCall(ident"$", node[i][1])) # add variable ($id)
                    else:
                        transform(node[i], args, attributes)    
                else:
                    transformCallNode(node[i])
        elif node.len > 1 and node[1].kind == nnkPrefix and node[1][0].strVal == INDIRECTION: # seq[]
            args.add(newLit(node[0].strVal)) # the variable name
            for i in 1..<node.len:
                transform(node[i], args, attributes)
        else:
            args.add(newLit(node[0].strVal)) # the variable name
            for i in 1..<node.len:
                transformCallNode(node[i])
    of nnkAsgn:
        transform(node[0], args, attributes) # resolve lhs
        args.add(newLit(VALUEMARK))
        args.add(newCall(ident"$", node[1])) # add value
    of nnkIntLit, nnkFloatLit, nnkCharLit:
        args.add(newCall(ident"$", node))
    of nnkStrLit:
        args.add(node)
    of nnkDiscardStmt:
      discard
    of nnkExprEqExpr:   # by=, timeout=, default=, ... handeled by findAttributes
      args.add(newLit(DATAVAL))
      args.add(newCall(ident"$", node[1]))
    of nnkDotExpr:
        transform(node[0], args, attributes)
        args.add(newLit(TYPEDESC))
        args.add(newCall(ident"$", node[1]))
    of nnkBracket:
        for i in 0..<node.len:
            case node[i].kind
            of nnkPrefix: # [$varname, "x", 4711
                args.add(newCall(ident"$", node[i][1]))
            of nnkIdent, nnkInfix:
                args.add(newCall(ident"$", node[i]))
            else:
                transform(node[i], args, attributes)
    else:
        raise newException(Exception, "Unsupported node.kind:" & $node.kind)


template processStmtList(body: NimNode) =
    if body.kind == nnkStmtList:
        for i in 0..<body.len:
            transform(body[i], args)
            if i < body.len-1: args.add(newLit(FIELDMARK))
    else:
        transform(body, args)

# ----------------------------
# proc related helper proc's
# ----------------------------

# ----------------------------
# Compile-time YdbVar builders
# ----------------------------
# The macros build YdbVar object literals directly instead of emitting a flat
# varargs string array that has to be parsed at runtime.  Structural tokens
# (prefix, name, markers, literal subscripts) are resolved here at compile time;
# runtime expressions (e.g. `$id`) are kept as-is.

proc concatStr(a, b: NimNode): NimNode =
  # Constant-fold `a & b` when both sides are string literals, otherwise emit `&`.
  if a.kind == nnkStrLit and b.kind == nnkStrLit:
    result = newLit(a.strVal & b.strVal)
  else:
    result = newCall(ident"&", a, b)


proc ydbVar*(prefix, name, value, typdesc: string, subscripts: Subscripts): YdbVar {.inline.} =
  # Runtime constructor emitted by the macros to build a YdbVar directly.
  result = YdbVar(prefix: prefix, name: name, value: value, typdesc: typdesc, subscripts: subscripts)


proc makeYdbVar(prefix, name, value, typdesc: NimNode, subscripts: seq[NimNode]): NimNode =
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
  if typdesc != nil:
    result.add(newTree(nnkExprColonExpr, ident"typdesc", typdesc))
  result.add(newTree(nnkExprColonExpr, ident"subscripts",
                     newTree(nnkPrefix, ident"@", arr)))


proc buildYdbVar(args: seq[NimNode]): NimNode =
  ## Compile-time equivalent of the former `seqToYdbVar`.
  var
    prefix: NimNode
    name: NimNode
    value: NimNode
    typdesc: NimNode
    subscripts: seq[NimNode]

  if args.len == 1:
    let a = args[0]
    if a.kind == nnkStrLit:
      let openPar = a.strVal.find('(')
      if openPar != -1:
        let closePar = a.strVal.rfind(')')
        for idx in a.strVal[openPar + 1 ..< closePar].split(','):
          subscripts.add(newLit(fasttrim(idx)))
        name = newLit(a.strVal[0 ..< openPar])
      elif a.strVal.len > 0 and a.strVal[0] in PREFIX_CHARS:
        prefix = newLit($(a.strVal[0]))
        name = a
      else:
        name = a
    else:
      name = a

  elif args[0].kind == nnkStrLit and args[0].strVal.len > 0 and args[0].strVal[0] in PREFIX_CHARS:
    prefix = args[0]
    let arg = args[1]
    if prefix.strVal == INDIRECTION:
      # Indirection: the name (and possibly embedded subscripts) is resolved at runtime by `resolveVar`.
      name = arg
    else:
      let pfx = prefix.strVal
      if pfx.len > 0 and pfx[0] in {'+', '-'}:
        name = concatStr(newLit(pfx[1..^1]), arg)
      else:
        name = concatStr(prefix, arg)

    if args.len > 2 and args[^2].kind == nnkStrLit and args[^2].strVal == TYPEDESC:
      typdesc = args[^1]
      if subscripts.len == 0: subscripts = args[2 .. ^3]
    elif args.len > 2 and args[^2].kind == nnkStrLit and args[^2].strVal == DATAVAL:
      value = args[^1]
      if subscripts.len == 0:
        subscripts = args[2 .. ^3]
      else:
        subscripts = subscripts[0 .. ^3]
    else:
      if subscripts.len == 0: subscripts = args[2 .. ^1]

  else:
    # local variable (no prefix)
    name = args[0]
    if args.len > 2 and args[^2].kind == nnkStrLit and args[^2].strVal == DATAVAL:
      value = args[^1]
      if subscripts.len == 0: subscripts = args[1 .. ^3]
    else:
      subscripts = args[1 .. ^1]

  makeYdbVar(prefix, name, value, typdesc, subscripts)


proc buildYdbVarList(args: seq[NimNode]): seq[NimNode] =
  ## Compile-time equivalent of the former `seqToYdbVars`.
  var vars: seq[NimNode]
  var
    prefix: NimNode
    name: NimNode
    value: NimNode
    subscripts: seq[NimNode]   # subscripts already attached to the variable
    subs: seq[NimNode]         # pending bare subscripts (merged on FIELDMARK/VALUEMARK)
    valueset: bool

  proc flush() =
    if subscripts.len == 0:
      subscripts = subs
    vars.add(makeYdbVar(prefix, name, value, nil, subscripts))
    prefix = nil
    name = nil
    value = nil
    subscripts = @[]
    subs = @[]
    valueset = false

  var i = 0
  while i < args.len:
    let arg = args[i]
    if arg.kind == nnkStrLit and arg.strVal == FIELDMARK:
      flush()
      inc i
      continue
    if arg.kind == nnkStrLit and arg.strVal == VALUEMARK:
      value = args[i + 1]
      valueset = true
      subscripts.add(subs)
      subs = @[]
      inc i
      continue

    # Set the prefix field (1..2 bytes)
    if name == nil and prefix == nil:
      if arg.kind == nnkStrLit and
          ((arg.strVal.len == 1 and arg.strVal[0] in PREFIX_CHARS) or
           (arg.strVal.len == 2 and arg.strVal[0] in PREFIX_CHARS and arg.strVal[1] in PREFIX_CHARS)):
        prefix = arg
        inc i
        continue

    # Name assignment
    if name == nil:
      if prefix != nil and prefix.strVal == INDIRECTION:
        # Indirection: resolved at runtime by `resolveVarPrefix`.
        name = arg
      else:
        if prefix != nil and prefix.strVal.len > 0 and prefix.strVal[0] in {'+', '-'}:
          name = concatStr(newLit(prefix.strVal[1..^1]), arg)
        elif prefix != nil:
          name = concatStr(prefix, arg)
        else:
          name = arg
      inc i
      continue

    # Subscript (after the name)
    if arg.kind == nnkStrLit and arg.strVal.startsWith(INDIRECTION_KEYS):
      for s in stringToSeq(arg.strVal):
        subs.add(newLit(s))
    else:
      if not valueset:
        subs.add(arg)
    inc i

  if name != nil:
    flush()

  result = vars


proc buildYdbVars(args: seq[NimNode]): NimNode =
  ## `YdbVar(...)` for a single variable (no seq needed) or
  ## `@[YdbVar(...), ...]` for several.
  let vars = buildYdbVarList(args)
  if vars.len == 1:
    return vars[0]
  var arr = newTree(nnkBracket)
  for v in vars:
    arr.add(v)
  newTree(nnkPrefix, ident"@", arr)


func getTimeout(arg: string): int =
    result = YDB_LOCK_TIMEOUT
    if arg.contains('.'):
      try: # float numeric timeout value?
        let f = parseFloat(arg)
        if f <= 2.147:
          result = (f * 1000000000).int
      except:
        discard
    else:
      try:  # int numeric timeout value?
        let i = parseFastInt(arg)
        if i <= YDB_LOCK_TIMEOUT:
          result = i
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
    var args: seq[NimNode]
    transform(body, args)
    newCall(ident"datax", buildYdbVar(args))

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


proc parseSeq[T](algo: string, ydbvar: YdbVar, uncompress: bool = false): seq[T] =
    var dbdata: string
    if algo == "lz4":
        dbdata = if uncompress: lz4.uncompress(getx(ydbvar)) else: getx(ydbvar)
    elif algo == "zstd":
        if uncompress: 
            var dctx = new_decompress_context()
            let buf = decompress(dctx, getx(ydbvar))
            dbdata = newString(buf.len)
            copyMem(dbdata[0].addr, buf[0].unsafeAddr, buf.len)    
            discard free_context(dctx)
        else:
            dbdata = getx(ydbvar)
    else:
        dbdata = if uncompress: zippy.uncompress(getx(ydbvar)) else: getx(ydbvar)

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


# The second parameter is the short postfix token used in the macro name:
# .seqString -> getxSEQSTRING, .seqInt -> getxSEQINT, etc.
template defineGetSeq(typeName, alias: untyped) =
  proc `getxseq typename`*(ydbvar: YdbVar): seq[typeName] =
    parseSeq[typeName]("", ydbvar)
  # Postfix: .seqString.gzip / .seqInt.gzip / ...
  proc `getxseq typeName gzip`*(ydbvar: YdbVar): seq[typeName] =    
    parseSeq[typeName]("gzip", ydbvar, uncompress=true)
  # Postfix: .seqString.zlib / .seqInt.zlib / ...    
  proc `getxseq typeName zlib`*(ydbvar: YdbVar): seq[typeName] =    
    parseSeq[typeName]("zlib", ydbvar, uncompress=true)
  proc `getxseq typeName lz4`*(ydbvar: YdbVar): seq[typeName] =    
    parseSeq[typeName]("lz4", ydbvar, uncompress=true)
  proc `getxseq typeName zstd`*(ydbvar: YdbVar): seq[typeName] =    
    parseSeq[typeName]("zstd", ydbvar, uncompress=true)

defineGetSeq(string, str)
defineGetSeq(int, int)
defineGetSeq(float, float)
defineGetSeq(bool, bool)


# --- Decompression, string level
# Counterparts of the yottadb.gzip/zlib/lz4/zstd compression procs.

proc decompressGzip*(data: string): string =
    zippy.uncompress(data)

proc decompressZlib*(data: string): string =
    zippy.uncompress(data)

proc decompressLz4*(data: string): string =
    lz4.uncompress(data)

proc decompressZstd*(data: string): string =
    var dctx = new_decompress_context()
    let buf = decompress(dctx, data)
    result = newString(buf.len)
    if buf.len > 0:
        copyMem(result[0].addr, buf[0].unsafeAddr, buf.len)
    discard free_context(dctx)

proc getxgzip*(ydbvar: YdbVar): string =
    decompressGzip(getx(ydbvar))

proc getxzlib*(ydbvar: YdbVar): string =
    decompressZlib(getx(ydbvar))

proc getxlz4*(ydbvar: YdbVar): string =
    decompressLz4(getx(ydbvar))

proc getxzstd*(ydbvar: YdbVar): string =
    decompressZstd(getx(ydbvar))

proc ydbRead(node: NimNode): NimNode =
    ## `^Global(..)` / `@var` -> `Get ^Global(..)` / `Get @var`
    var args: seq[NimNode]
    transform(node, args, @[DEFAULT])
    let (typename, _) = getApiName("get", args)
    newCall(ident(typename), buildYdbVar(args))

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
    var args: seq[NimNode]
    processStmtList(body)
    newCall(ident"killnodex", buildYdbVars(args))


#================
# Kill
#================
proc killx*(ydbvars: seq[YdbVar]) =
    for ydbvar in ydbvars:
        ydb_delete(keyOfResolved(ydbvar, true), YDB_DEL_TREE)

proc killx*(ydbvar: YdbVar) =
    ydb_delete(keyOfResolved(ydbvar, true), YDB_DEL_TREE)

macro Kill*(body: untyped): untyped =
    var args: seq[NimNode]
    processStmtList(body)
    newCall(ident"killx", buildYdbVars(args))


#================
# Delexcl
#================
proc delexclx*(ydbvars: seq[YdbVar]) =
    var names: seq[string]
    for ydbvar in ydbvars:
        if needsNormalization(ydbvar):
            names.add(resolveVarPrefix(ydbvar).name)
        else:
            names.add(ydbvar.name)
    ydb_delete_excl(names)

proc delexclx*(ydbvar: YdbVar) =
    var names: seq[string]
    if needsNormalization(ydbvar):
        names.add(resolveVarPrefix(ydbvar).name)
    else:
        names.add(ydbvar.name)
    ydb_delete_excl(names)

macro Delexcl*(body: untyped): untyped =
    var args: seq[NimNode]
    processStmtList(body)
    newCall(ident"delexclx", buildYdbVars(args))


#================
# Increment
#================
proc incrementx*(ydbvar: YdbVar): int =
    let inc = if ydbvar.value.len == 0: 1 else: parseFastInt(ydbvar.value)
    ydb_increment(keyOfResolved(ydbvar, false), inc)

macro Increment*(body: untyped): untyped =
    var args: seq[NimNode]
    transform(body, args, @[BY])
    newCall(ident"incrementx", buildYdbVar(args))


#================
# Lockdecr
#================
proc lockdecrx(timeout: int, ydbvars: seq[YdbVar]) =
    # Decrement Lock count for variable
    for ydbvar in ydbvars:
        if needsNormalization(ydbvar):
            let v = resolveVarPrefix(ydbvar)
            ydb_lock_decr(keyOf(v))
        else:
            ydb_lock_decr(keyOf(ydbvar))

proc lockincrx(timeout: int, ydbvars: seq[YdbVar]) =
    # Increment Lock count for variable(s)
    for ydbvar in ydbvars:
        if needsNormalization(ydbvar):
            let v = resolveVarPrefix(ydbvar)
            ydb_lock_incr(timeout, keyOf(v))
        else:
            ydb_lock_incr(timeout, keyOf(ydbvar))


#================
# Lock
#================
proc lockx*(initialTimeout: int, ydbvars: seq[YdbVar]) =
    var timeout = initialTimeout
    var vars: seq[Subscripts]
    var incvars: seq[YdbVar]
    var decvars: seq[YdbVar]

    template handleVar(v: YdbVar) =
        # timeout from Lock: ^GBL, timeout=12345
        if v.name == DATAVAL:
            discard
        elif v.name == TIMEOUT and v.value != "":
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
    var args: seq[NimNode]
    processStmtList(body)
    # timeout is passed as a plain int argument (extracted from the DATAVAL marker)
    var timeoutArg: NimNode
    if args.len > 2 and args[^2].kind == nnkStrLit and args[^2].strVal == DATAVAL:
        timeoutArg = newCall(ident"getTimeout", args[^1])
    else:
        timeoutArg = newLit(YDB_LOCK_TIMEOUT)
    newCall(ident"lockx", timeoutArg, buildYdbVars(args))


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
    var args: seq[NimNode]
    processStmtList(body)
    newCall(ident"setx", buildYdbVars(args))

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
  YDB_PREFIXES = ["^", INDIRECTION]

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
    var args: seq[NimNode]
    transform(node[0], args)                                   # lhs
    args.add(newLit(VALUEMARK))
    args.add(newCall(ident"$", rewriteYdb(node[1])))           # rhs (may read too)
    newCall(ident"setx", buildYdbVars(args))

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
# Query Iterators
# --------------------
# `cur` is a reusable key cursor: `ydb_node_next` / `ydb_node_previous`
# advance it in place, so no key has to be rebuilt per node.
template walkNodes(reverse: static bool, ydbvar: YdbVar, body: untyped) =
  let v = resolveVar(ydbvar)
  var cur {.inject.} = initYdbKey(v.name, v.subscripts)
  let level = filterLevel(v)
  if v.hasRange: cur.setSub(level, rangeStart(v, reverse))
  let stopAt = rangeStopAt(v, reverse)
  var matcher: regexlib.Regex2
  if v.hasFilter: matcher = regexlib.re2(v.pattern)
  var started = false
  template outOfRange(): bool =
    v.hasRange and cur.nsubs > level and cur.subscript(level) == stopAt
  template filtered(): bool =
    v.hasFilter and cur.nsubs > level and
      not regexlib.contains(cur.subscript(level), matcher)
  template rawStep(): int =
    # A range includes its start key, which `ydb_node_next` would skip.
    if v.hasRange and not started:
      started = true
      if ydb_data(cur) mod 10 == 1: YDB_OK
      else: (when reverse: ydb_node_previous(cur) else: ydb_node_next(cur))
    else:
      (when reverse: ydb_node_previous(cur) else: ydb_node_next(cur))
  template step(): int =
    # Skip nodes outside the range and nodes the filter rejects.
    block:
      var rc = rawStep()
      while rc == YDB_OK and (outOfRange() or filtered()):
        if outOfRange():
          rc = YDB_ERR_NODEEND
          break
        rc = rawStep()
      rc
  var rc {.inject.} = step()
  while rc == YDB_OK:
    body
    rc = step()

# returns ^global(key,..)
iterator QueryItrx*(reverse: static bool, ydbvar: YdbVar): string =
  walkNodes(reverse, ydbvar):
    yield keysToString(cur)

# returns @["1"], @["2"], ...
iterator QueryItrxKEYS*(reverse: static bool, ydbvar: YdbVar): seq[string] =
  walkNodes(reverse, ydbvar):
    yield cur.toSeq()

iterator QueryItrxKV*(reverse: static bool, ydbvar: YdbVar): (string, string) =
  walkNodes(reverse, ydbvar):
    yield(keysToString(cur), ydb_get(cur))

iterator QueryItrxSV*(reverse: static bool, ydbvar: YdbVar): (seq[string], string) =
  walkNodes(reverse, ydbvar):
    yield (cur.toSeq(), ydb_get(cur))

iterator QueryItrxVAL*(reverse: static bool, ydbvar: YdbVar): string =
  walkNodes(reverse, ydbvar):
    yield ydb_get(cur)

iterator QueryItrxCOUNT*(reverse: static bool, ydbvar: YdbVar): int =
  var cnt = 0
  walkNodes(reverse, ydbvar):
    inc cnt
  yield cnt


# --------------------
# Order Iterators
# --------------------
template walkOrderNodes(reverse: static bool, ydbvar: YdbVar, body: untyped) =
  let v = resolveVar(ydbvar)
  var cur {.inject.} = initYdbKey(v.name, v.subscripts)
  let level = rangeLevel(v)
  if v.hasRange: cur.setSub(level, rangeStart(v, reverse))
  elif v.autoChildren and ydb_data(cur) >= 10:
    # The literal subscript addresses a node: walk its children. A key without
    # children stays the start point of the level (`$ORDER` semantics).
    cur.addSub(EMPTY_STRING)
  let stopAt = rangeStopAt(v, reverse)
  var matcher: regexlib.Regex2
  if v.hasFilter: matcher = regexlib.re2(v.pattern)
  var nextSub: string
  var started = false
  template rawStep(): int =
    # A range includes its start key, which `$ORDER` would skip.
    if v.hasRange and not started:
      started = true
      if ydb_data(cur) != 0:
        nextSub = cur.subscript(level)
        YDB_OK
      else:
        (when reverse: ydb_subscript_previous(cur, nextSub)
         else: ydb_subscript_next(cur, nextSub))
    else:
      (when reverse: ydb_subscript_previous(cur, nextSub)
       else: ydb_subscript_next(cur, nextSub))
  template step(): int =
    # Stop at the range end, skip keys the filter rejects.
    block:
      var rc = rawStep()
      while rc == YDB_OK and ((v.hasRange and nextSub == stopAt) or
                              (v.hasFilter and not regexlib.contains(nextSub, matcher))):
        if v.hasRange and nextSub == stopAt:
          rc = YDB_ERR_NODEEND
          break
        rc = rawStep()
      rc
  while true:
    let rc = step()
    if rc != YDB_OK: break
    cur.key = nextSub
    body

# returns ^global(key,..)
iterator OrderItrx*(reverse: static bool, ydbvar: YdbVar): string =
  walkOrderNodes(reverse, ydbvar):
    yield cur.key

iterator OrderItrxKEYS*(reverse: static bool, ydbvar: YdbVar): seq[string] =
  walkOrderNodes(reverse, ydbvar):
    yield cur.toSeq()

iterator OrderItrxVAL*(reverse: static bool, ydbvar: YdbVar): string =
  walkOrderNodes(reverse, ydbvar):
    yield ydb_get(cur)

iterator OrderItrxKV*(reverse: static bool, ydbvar: YdbVar): (string, string) =
  walkOrderNodes(reverse, ydbvar):
    yield (cur.key, ydb_get(cur))

iterator OrderItrxSV*(reverse: static bool, ydbvar: YdbVar): (seq[string], string) =
  walkOrderNodes(reverse, ydbvar):
    yield (cur.toSeq(), ydb_get(cur))

iterator OrderItrxKEY*(reverse: static bool, ydbvar: YdbVar): string =
  walkOrderNodes(reverse, ydbvar):
    yield keysToString(cur)

iterator OrderItrxCOUNT*(reverse: static bool, ydbvar: YdbVar): int =
  var cnt = 0
  walkOrderNodes(reverse, ydbvar):
    inc cnt
  yield cnt


# ----------------------------------
# Query template and procs
# ---------------------------------- 
type QueryType = enum
    qtNext,
    qtCount,
    qtKey,
    qtKeys,
    qtKv,
    qtValue

template walkQ[T](qt: static QueryType, ydbvar: YdbVar, reverse: static bool): T =
    let v = resolveVar(ydbvar)
    var cur = initYdbKey(v.name, v.subscripts)
    let level = filterLevel(v)
    if v.hasRange: cur.setSub(level, rangeStart(v, reverse))
    let stopAt = rangeStopAt(v, reverse)
    var matcher: regexlib.Regex2
    if v.hasFilter: matcher = regexlib.re2(v.pattern)
    var started = false
    template outOfRange(): bool =
        v.hasRange and cur.nsubs > level and cur.subscript(level) == stopAt
    template filtered(): bool =
        v.hasFilter and cur.nsubs > level and
            not regexlib.contains(cur.subscript(level), matcher)
    template rawStep(): int =
        if v.hasRange and not started:
            started = true
            if ydb_data(cur) mod 10 == 1: YDB_OK
            else: (when reverse: ydb_node_previous(cur) else: ydb_node_next(cur))
        else:
            (when reverse: ydb_node_previous(cur) else: ydb_node_next(cur))
    template step(): int =
        # Skip nodes outside the range and nodes the filter rejects.
        block:
            var rc = rawStep()
            while rc == YDB_OK and (outOfRange() or filtered()):
                if outOfRange():
                    rc = YDB_ERR_NODEEND
                    break
                rc = rawStep()
            rc
    when qt == qtnext:
        if step() == YDB_OK: keysToString(cur)
        else: EMPTY_STRING
    elif qt  == qtCount:
        var cnt = 0
        while step() == YDB_OK:
            inc cnt
        cnt
    elif qt == qtKeys:
        if step() == YDB_OK: cur.toSeq()
        else: EMPTY_KEYS
    elif qt == qtKv:
        if step() == YDB_OK:
            (keysToString(cur), ydb_get(cur))
        else:
            (EMPTY_STRING, EMPTY_STRING)
    elif qt == qtValue:
        if step() == YDB_OK: ydb_get(cur)
        else: EMPTY_STRING
    else:
        default(T)


# ----------------------------------
# Order template and procs
# ---------------------------------- 
template walkO[T](qt: static QueryType, ydbvar: YdbVar, reverse: static bool): T =
    let v = resolveVar(ydbvar)
    let name = v.name
    var subs = v.subscripts
    var cur = initYdbKey(name, subs)
    let level = rangeLevel(v)
    if v.hasRange: cur.setSub(level, rangeStart(v, reverse))
    let stopAt = rangeStopAt(v, reverse)
    var matcher: regexlib.Regex2
    if v.hasFilter: matcher = regexlib.re2(v.pattern)
    var nextSub: string
    var started = false
    template rawStep(): int =
        # A range includes its start key, which `$ORDER` would skip.
        if v.hasRange and not started:
            started = true
            if ydb_data(cur) != 0:
                nextSub = cur.subscript(level)
                YDB_OK
            else:
                (when reverse: ydb_subscript_previous(cur, nextSub)
                 else: ydb_subscript_next(cur, nextSub))
        else:
            (when reverse: ydb_subscript_previous(cur, nextSub)
             else: ydb_subscript_next(cur, nextSub))
    template step(): int =
        # Stop at the range end, skip keys the filter rejects.
        block:
            var rc = rawStep()
            while rc == YDB_OK and ((v.hasRange and nextSub == stopAt) or
                                    (v.hasFilter and not regexlib.contains(nextSub, matcher))):
                if v.hasRange and nextSub == stopAt:
                    rc = YDB_ERR_NODEEND
                    break
                rc = rawStep()
            rc
    when qt == qtnext:
        let rc = step()
        if rc == YDB_OK: nextSub
        else: EMPTY_STRING
    elif qt == qtCount:
        while step() == YDB_OK:
          inc result
          if subs.len > 0: subs[^1] = nextSub
          else: subs.add(nextSub)
        result
    elif qt == qtKeys:
        let rc = step()
        if rc != YDB_OK: return @[]
        if subs.len > 0:
            subs[^1] = nextSub
        else:
            subs.add(nextSub)
        subs
    elif qt == qtKey:
        let rc = step()
        if rc == YDB_OK:
            if subs.len > 0:
              subs[^1] = nextSub
            else:
              subs.add(nextSub)
            keysToString(cur)
        else:
            EMPTY_STRING
    elif qt == qtValue:
        let rc = step()
        if rc != YDB_OK: return EMPTY_STRING
        if subs.len > 0:
            subs[^1] = nextSub
        else:
            subs.add(nextSub)
        ydb_get(cur)
    elif qt == qtKv:
        let rc = step()
        if rc != YDB_OK: return (EMPTY_STRING, EMPTY_STRING)
        if subs.len > 0:
            subs[^1] = nextSub
        else:
            subs.add(nextSub)
        (nextSub, ydb_get(cur))
    else:
        default(T)

#================
# Query:
#================
proc Queryx*(isReverse: static bool, ydbvar: YdbVar): string =
  walkQ[string](qtNext, ydbvar, isReverse)

proc QueryxKEYS*(isReverse: static bool, ydbvar: YdbVar): seq[string] =
  walkQ[seq[string]](qtKeys, ydbvar, isReverse)

proc QueryxKV*(isReverse: static bool, ydbvar: YdbVar): (string, string) =
  walkQ[(string, string)](qtKv, ydbvar, isReverse)

proc QueryxVAL*(isReverse: static bool, ydbvar: YdbVar): string =
  walkQ[string](qtValue, ydbvar, isReverse)

proc QueryxCOUNT*(isReverse: static bool, ydbvar: YdbVar): int =
  walkQ[int](qtCount, ydbvar, isReverse)

# ----------------------------------------
# Traversal macros (`Order`, `Query`, ...)
# ----------------------------------------
func isLiteralSubscript(node: NimNode): bool =
    ## `true` for a subscript written as a literal in the DSL: `"M"`, `4711`,
    ## `1.5`. Numbers arrive as `$(4711)` from `transformCallNode`, variables and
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
    var args: seq[NimNode]
    transform(stripRange(stripFilter(body, patternN), true, fromN, toN), args)
    let (apiName, reverse) = getApiName(basename, args)
    var ydbvar = buildYdbVar(args)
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
  walkO[string](qtNext, ydbvar, isReverse)

proc OrderxKEY*(isReverse: static bool, ydbvar: YdbVar): string =
  walkO[string](qtKey, ydbvar, isReverse)

proc OrderxKEYS*(isReverse: static bool, ydbvar: YdbVar): seq[string] =
  walkO[seq[string]](qtKeys, ydbvar, isReverse)

proc OrderxKV*(isReverse: static bool, ydbvar: YdbVar): (string, string) =
  walkO[(string, string)](qtKv, ydbvar, isReverse)

proc OrderxVAL*(isReverse: static bool, ydbvar: YdbVar): string =
  walkO[string](qtValue, ydbvar, isReverse)

proc OrderxCOUNT*(isReverse: static bool, ydbvar: YdbVar): int =
  walkO[int](qtCount, ydbvar, isReverse)

macro Order*(body: untyped): untyped =
    traversalCall(body, "Order")

macro OrderItr*(body: untyped): untyped =
    traversalCall(body, "OrderItr", implicitChildLevel = true)


#================
# CallM:
#================
proc setupCTX(node: JsonNode, level: var int, subs: var seq[string]) =
  case node.kind
  of JObject:
    for key, value in node.pairs:
      inc level
      if subs.len < level: subs.add(key)
      setupCTX(value, level, subs)
      dec level
      subs.delete(level)
  of JArray:
    for item in node.elems:
      setupCTX(item, level, subs)
  else:
    # (String, Int, etc.) einfach ausgeben
    var value: string
    if node.kind == JString:
        value = node.getStr()
    elif node.kind == JInt:
        value = $node.getInt()
    elif node.kind == JFloat:
        value = $node.getFloat()
    elif node.kind == JBool:
        value = $node.getBool()
    else:
        echo "Unknown datatype ", node.kind
        return
    ydb_set(keyOf("CTX", subs), value)

proc callmx*(args: varargs[string]): string =
    var ctxKey = initYdbKey("CTX")
    ydb_delete(ctxKey, YDB_DEL_NODE)

    if args.len == 2 and args[1][0] == '{' and args[1][^1] == '}': # Try to parse Json
        # JSON passed
        let data = parseJson(args[1])
        var indent : seq[string]
        var level = 0
        setupCTX(data, level, indent)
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
    var args: seq[NimNode]
    processStmtList(body)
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
    ## Create a database Lock named ^LOCKS(int.high) while executing the body
    Lock: {+^LOCKS(int.high)}
    try:
        body
    except:
        echo "Exception while locking body: ", getCurrentExceptionMsg()
    Lock: {-^LOCKS(int.high)}

template withlock*(lockid: untyped, body: untyped): untyped =
    ## Create a database Lock named ^LOCKS(lockid) while executing the body
    Lock: {+^LOCKS(lockid)}
    try:
        body
    except:
        echo "Exception while locking body: ", getCurrentExceptionMsg()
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
