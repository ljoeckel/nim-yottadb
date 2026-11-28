import std/[unittest, strformat]
import yottadb

# Systematic Set/Get coverage for globals.
#   * local variables:        setgetlocal.nim
#   * indirection-heavy cases: indirection.nim
#   * Query / Order:          dsl_test.nim, dsliterators.nim
#   * sequence values:        sequences.nim

proc testBasics() =
  Kill: ^T
  Set: ^T = 1
  assert "1" == Get ^T
  assert "1" == Get(^T)
  assert Get ^T == "1"

  Set:
    ^T1 = 10
    ^T2 = 20
    ^T3 = 30
  assert "10" == Get ^T1
  assert "20" == Get ^T2
  assert "30" == Get ^T3

  # value forms: literals, expressions, variables and a Get as RHS
  let someInt = 11
  Set:
    ^T("int") = 42
    ^T("float") = 1.5
    ^T("char") = 'x'
    ^T("string") = "abc"
    ^T("bool") = true
    ^T("expr") = 2 + 3 * 4
    ^T("var") = someInt
  assert "42" == Get ^T("int")
  assert "1.5" == Get ^T("float")
  assert "x" == Get ^T("char")
  assert "abc" == Get ^T("string")
  assert "true" == Get ^T("bool")
  assert "14" == Get ^T("expr")
  assert "11" == Get ^T("var")

  # a Get can be the value of a separate Set statement
  Set: ^T("copy") = Get ^T("string")
  assert "abc" == Get ^T("copy")

  # missing nodes read as an empty string
  assert "" == Get ^T("missing")
  assert "" == Get ^T(1, 2, 3)


proc testSubscriptForms() =
  Kill: ^SUB
  let i = 7
  let f = 2.5
  let s = "str"
  let d = 99
  let x = "xx"
  let subs: Subscripts = @["a", "b"]
  let iseq = @[1, 2]

  Set:
    ^SUB = "root"
    ^SUB(1) = "int-literal"
    ^SUB(1.5) = "float-literal"
    ^SUB("s") = "string-literal"
    ^SUB(i) = "int-var"
    ^SUB(f) = "float-var"
    ^SUB(s) = "string-var"
    ^SUB(i + 10) = "int-infix"
    ^SUB($d) = "dollar"
    ^SUB(s & "x") = "string-infix"
    ^SUB(@["a", 1, $x]) = "inline-seq"
    ^SUB(subs) = "seq-var"
    ^SUB(iseq) = "int-seq"
    ^SUB("mixed", i, f) = "mixed"

  assert "root" == Get ^SUB
  assert "int-literal" == Get ^SUB(1)
  assert "float-literal" == Get ^SUB(1.5)
  assert "string-literal" == Get ^SUB("s")
  assert "int-var" == Get ^SUB(i)
  assert "float-var" == Get ^SUB(f)
  assert "string-var" == Get ^SUB(s)
  assert "int-infix" == Get ^SUB(i + 10)
  assert "dollar" == Get ^SUB($d)
  assert "string-infix" == Get ^SUB(s & "x")
  assert "inline-seq" == Get ^SUB("a", "1", "xx")
  assert "seq-var" == Get ^SUB("a", "b")
  assert "int-seq" == Get ^SUB(1, 2)
  assert "mixed" == Get ^SUB("mixed", 7, 2.5)

  # the same node can be addressed through a seq and literals
  assert Get ^SUB(subs) == Get ^SUB("a", "b")
  assert Get ^SUB(iseq) == Get ^SUB(1, 2)
  assert Get ^SUB(@["a", 1, $x]) == Get ^SUB("a", "1", "xx")

  # a seq followed by further literal subscripts
  let ext = @["users", "46"]
  Set: ^SUB(ext, "name") = "Martina"
  assert "Martina" == Get ^SUB(ext, "name")
  assert "Martina" == Get ^SUB("users", "46", "name")



proc testConversions() =
  Kill: ^CV
  Set:
    ^CV("int") = int.high
    ^CV("int8.high") = int8.high
    ^CV("int8.low") = int8.low
    ^CV("int16.high") = int16.high
    ^CV("int16.low") = int16.low
    ^CV("int32.high") = int32.high
    ^CV("int32.low") = int32.low
    ^CV("int64.high") = int64.high
    ^CV("int64.low") = int64.low
    ^CV("uint") = uint.high
    ^CV("uint8.high") = uint8.high
    ^CV("uint8.low") = uint8.low
    ^CV("uint16.high") = uint16.high
    ^CV("uint16.low") = uint16.low
    ^CV("uint32.high") = uint32.high
    ^CV("uint32.low") = uint32.low
    ^CV("uint64.high") = uint64.high
    ^CV("uint64.low") = uint64.low
    ^CV("float") = 3.1414
    ^CV("float32") = 3.1414
    ^CV("float64") = 3.1414
    ^CV("true") = true
    ^CV("false") = false
    ^CV("neg") = -1
    ^CV("frac") = 1.1
    ^CV("plus") = "+1"
    ^CV("zeros") = "00"
    ^CV("negzero") = "-0"

  assert int.high == Get ^CV("int").int
  assert int.high == Get ^CV("int").Int          # postfix is case-insensitive
  assert int8.high == Get ^CV("int8.high").int8
  assert int8.low == Get ^CV("int8.low").int8
  assert int16.high == Get ^CV("int16.high").int16
  assert int16.low == Get ^CV("int16.low").int16
  assert int32.high == Get ^CV("int32.high").int32
  assert int32.low == Get ^CV("int32.low").int32
  assert int64.high == Get ^CV("int64.high").int64
  assert int64.low == Get ^CV("int64.low").int64
  assert uint.high == Get ^CV("uint").uint
  assert uint8.high == Get ^CV("uint8.high").uint8
  assert uint8.low == Get ^CV("uint8.low").uint8
  assert uint16.high == Get ^CV("uint16.high").uint16
  assert uint16.low == Get ^CV("uint16.low").uint16
  assert uint32.high == Get ^CV("uint32.high").uint32
  assert uint32.low == Get ^CV("uint32.low").uint32
  assert uint64.high == Get ^CV("uint64.high").uint64
  assert uint64.low == Get ^CV("uint64.low").uint64
  assert 3.1414 == Get ^CV("float").float
  assert 3.1414.float32 == Get ^CV("float32").float32
  assert 3.1414.float64 == Get ^CV("float64").float64
  assert true == Get ^CV("true").bool
  assert false == Get ^CV("false").bool

  # a missing node converts to the default value of the target type
  assert 0 == Get ^CV("missing").int
  assert 0.0 == Get ^CV("missing").float
  assert false == Get ^CV("missing").bool

  # accepted spellings of numeric values
  assert 1 == Get ^CV("plus").int
  assert 0 == Get ^CV("zeros").int
  assert 0 == Get ^CV("negzero").int
  assert -1 == Get ^CV("neg").int
  assert 1.1 == Get ^CV("frac").float

  # values that do not fit the requested type
  doAssertRaises(RangeDefect): discard Get ^CV("int").int8
  doAssertRaises(RangeDefect): discard Get ^CV("int").int16
  doAssertRaises(RangeDefect): discard Get ^CV("int").int32
  doAssertRaises(ValueError): discard Get ^CV("uint64.high").int8
  doAssertRaises(RangeDefect): discard Get ^CV("uint64.high").uint16
  doAssertRaises(RangeDefect): discard Get ^CV("uint64.high").uint32
  doAssertRaises(ValueError): discard Get ^CV("frac").int
  doAssertRaises(ValueError): discard Get ^CV("neg").uint

proc testLimits() =
  Kill: ^LIM
  # 32 subscript levels: rejected by YottaDB
  doAssertRaises(YdbError):
    Set: ^LIM(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32) = "xxx"

  # exactly 31 levels work, written out ...
  Set: ^LIM(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31) = "xxx"
  assert "xxx" == Get ^LIM(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31)

  # ... through a seq ...
  let subs = @["1","2","3","4","5","6","7","8","9","10","11","12","13","14","15","16","17","18","19","20","21","22","23","24","25","26","27","28","29","30","31"]
  Set: ^LIM(subs) = "xy"
  assert "xy" == Get ^LIM(subs)

  # ... and through an indirection name
  let gbl = "^LIM(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31)"
  Set: @gbl = "zz"
  assert "zz" == Get @gbl

  # repeated Set/Get with computed subscripts (one statement per loop turn)
  for i in 0..4:
    Set: ^LIM2(i) = i
    assert i == Get ^LIM2(i).int
  
proc testReadModifyWrite() =
  let subs = @["4711", "Acc123"]
  Set: ^CUST2(subs) = 1500
  var amount = Get ^CUST2(subs).int
  amount += 1500
  Set: ^CUST2(subs) = amount
  assert amount == Get ^CUST2(subs).int

  Set: ^CUST2(subs) = 1500.50
  var famount = Get ^CUST2(subs).float
  famount += 1500.50
  Set: ^CUST2(subs) = famount
  assert famount == Get ^CUST2(subs).float

proc testExpressionContext() =
  Kill: ^EX
  Set:
    ^EX("a") = "a"
    ^EX("n") = 42
    ^EX("f") = 1.5

  # Get on both sides of a comparison
  if Get ^EX("a") == "a": assert true else: assert false
  if "a" == Get ^EX("a"): assert true else: assert false
  if Get ^EX("n").int == 42: assert true else: assert false
  if 42 == Get ^EX("n").int: assert true else: assert false
  if 1.5 == Get ^EX("f").float: assert true else: assert false
  if (Get ^EX("n").int) == 42: assert true else: assert false

  # command form binds to the leftmost operand of the expression
  assert Get ^EX("n").int + 1 == 43
  assert Get ^EX("n").int == 42
  assert Get ^EX("n").int > 41

  # Get as an operand of `&` and inside a tuple
  assert "a" & "a" == Get ^EX("a") & Get ^EX("a")
  assert "aa" == (Get ^EX("a")) & (Get ^EX("a"))
  let (a, n) = (Get ^EX("a"), Get ^EX("n").int)
  assert a == "a" and n == 42

  # nested in a formatted string
  let msg = fmt"{a}:{n}"
  assert "a:42" == msg


proc testIndirection() =
  var gbl = "^IND"
  Kill @gbl
  Set: @gbl = "root"
  assert "root" == Get @gbl
  assert "root" == Get @"^IND"          # key given as a string literal
  assert 1 == Data @"^IND"

  # name plus DSL subscripts
  Set: @gbl(1) = 1
  assert "1" == Get ^IND(1)
  assert "1" == Get @gbl(1)
  Set: @gbl(1, "A") = "1A"
  assert "1A" == Get ^IND(1, "A")
  assert "1A" == Get @gbl(1, "A")

  # the name itself may carry subscripts
  gbl = "^IND(1,A)"
  assert "1A" == Get @gbl
  Set: @gbl = "1A2"
  assert "1A2" == Get ^IND(1, "A")

  # ... and can still be extended
  gbl = "^IND2(123)"
  Set: @gbl = "base"
  Set: @gbl(1) = "ext"                  # -> ^IND2(123,1)
  assert "ext" == Get ^IND2(123, 1)
  assert "ext" == Get @gbl(1)

  # @[..] as a subscript sequence of an indirection
  let id = "42"
  gbl = "^IND3"
  Set: @gbl(@["XYZ", id, "ABC"]) = "seq"
  assert "seq" == Get ^IND3("XYZ", "42", "ABC")
  assert "seq" == Get @gbl(@["XYZ", id, "ABC"])

  # computed subscripts in indirection form (literal, string, infix, $)
  let base = "^IND4"
  for n in 0..<2:
    Set:
      @base(n) = n
      @base("X", n) = n
      @base(n + 1000) = n + 1000
      @base($n, n) = n
      @base($(n + 2000), n) = n + 2000
  assert "1" == Get ^IND4(1)
  assert "1" == Get ^IND4("X", 1)
  assert "1001" == Get ^IND4(1001)
  assert "1" == Get ^IND4("1", 1)
  assert "2001" == Get ^IND4(2001, 1)

proc testDefaults() =
  Kill: ^DEF
  assert "" == Get ^DEF(4711)

  assert "4711" == Get (^DEF(4711), default=4711)
  assert 4711 == Get (^DEF(4711), default=4711).int

  let gbl = "^DEF(4712)"
  assert "" == Get @gbl
  assert 4712 == Get (@gbl, default=4712).int

  assert "" == Get @gbl("Test2")
  assert "test2" == Get (@gbl("Test2"), default="test2")


if isMainModule:
    test "Basics": testBasics()
    test "Subscript forms": testSubscriptForms()
    test "Conversions": testConversions()
    test "Expression context": testExpressionContext()
    test "Defaults": testDefaults()
    test "Limits": testLimits()
    test "Read-modify-write": testReadModifyWrite()
    test "Indirection": testIndirection()