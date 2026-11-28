import std/[unittest]
import yottadb

# Systematic Set/Get coverage for local variables.
# Globals are covered in `setget.nim`, indirection in `indirection.nim`.
# YottaDB local names must not contain underscores.

proc testLocalBasics() =
  Kill: LCLBASE
  Set: LCLBASE = "root"
  assert "root" == Get LCLBASE
  assert "root" == Get(LCLBASE)

  Set:
    LCLA = "a"
    LCLB = "b"
  assert "a" == Get LCLA
  assert "b" == Get LCLB

  # value forms: literals, expressions, variables and a Get as RHS
  let someInt = 11
  Set:
    LCLBASE("int") = 42
    LCLBASE("float") = 1.5
    LCLBASE("char") = 'x'
    LCLBASE("string") = "abc"
    LCLBASE("bool") = true
    LCLBASE("expr") = 2 + 3 * 4
    LCLBASE("var") = someInt
  assert "42" == Get LCLBASE("int")
  assert "1.5" == Get LCLBASE("float")
  assert "x" == Get LCLBASE("char")
  assert "abc" == Get LCLBASE("string")
  assert "true" == Get LCLBASE("bool")
  assert "14" == Get LCLBASE("expr")
  assert "11" == Get LCLBASE("var")

  Set: LCLBASE("copy") = Get LCLBASE("string")
  assert "abc" == Get LCLBASE("copy")

  # unlike a global, reading an undefined local raises LVUNDEF
  assert 0 == Data LCLBASE("missing")


proc testLocalSubscriptForms() =
  Kill: LCLSUB
  let i = 7
  let f = 2.5
  let s = "str"
  let d = 99
  let x = "xx"
  let subs: Subscripts = @["a", "b"]
  let iseq = @[1, 2]

  Set:
    LCLSUB = "root"
    LCLSUB(1) = "int-literal"
    LCLSUB(1.5) = "float-literal"
    LCLSUB("s") = "string-literal"
    LCLSUB(i) = "int-var"
    LCLSUB(f) = "float-var"
    LCLSUB(s) = "string-var"
    LCLSUB(i + 10) = "int-infix"
    LCLSUB($d) = "dollar"
    LCLSUB(s & "x") = "string-infix"
    LCLSUB(@["a", 1, $x]) = "inline-seq"
    LCLSUB(subs) = "seq-var"
    LCLSUB(iseq) = "int-seq"
    LCLSUB("mixed", i, f) = "mixed"
    LCLSUB("1,1") = "comma"          # one subscript containing a comma

  assert "root" == Get LCLSUB
  assert "int-literal" == Get LCLSUB(1)
  assert "float-literal" == Get LCLSUB(1.5)
  assert "string-literal" == Get LCLSUB("s")
  assert "int-var" == Get LCLSUB(i)
  assert "float-var" == Get LCLSUB(f)
  assert "string-var" == Get LCLSUB(s)
  assert "int-infix" == Get LCLSUB(i + 10)
  assert "dollar" == Get LCLSUB($d)
  assert "string-infix" == Get LCLSUB(s & "x")
  assert "inline-seq" == Get LCLSUB("a", "1", "xx")
  assert "seq-var" == Get LCLSUB("a", "b")
  assert "int-seq" == Get LCLSUB(1, 2)
  assert "mixed" == Get LCLSUB("mixed", 7, 2.5)
  assert "comma" == Get LCLSUB("1,1")
  assert 1 == Data LCLSUB("1,1")

  # the same node can be addressed through a seq and literals
  assert Get LCLSUB(subs) == Get LCLSUB("a", "b")
  assert Get LCLSUB(iseq) == Get LCLSUB(1, 2)
  assert Get LCLSUB(@["a", 1, $x]) == Get LCLSUB("a", "1", "xx")

  # a seq followed by further literal subscripts
  let ext = @["users", "46"]
  Set: LCLSUB(ext, "name") = "Martina"
  assert "Martina" == Get LCLSUB(ext, "name")
  assert "Martina" == Get LCLSUB("users", "46", "name")


proc testLocalConversions() =
  Kill: LCLCV
  Set:
    LCLCV("int") = 42
    LCLCV("float") = 1.5
    LCLCV("bool") = true
    LCLCV("seqInt") = @[1, 2, 3]
    LCLCV("seqString") = @["a", "b"]
  assert 42 == Get LCLCV("int").int
  assert 42.0 == Get LCLCV("int").float
  assert 1.5 == Get LCLCV("float").float
  assert true == Get LCLCV("bool").bool
  assert @[1, 2, 3] == Get LCLCV("seqInt").seqInt
  assert @["a", "b"] == Get LCLCV("seqString").seqString
  doAssertRaises(ValueError): discard Get LCLCV("float").int


proc testLocalGlobalNamespace() =
  Kill: ^NS
  Kill: NS
  Set:
    ^NS = "global"
    NS = "local"
  assert "global" == Get ^NS
  assert "local" == Get NS

  Kill: NS
  assert 0 == Data NS
  assert "global" == Get ^NS


proc testLocalData() =
  Kill: LCLDTA
  Set: LCLDTA = "value"
  assert 1 == Data LCLDTA
  Set: LCLDTA(1, 1) = "child"
  assert 11 == Data LCLDTA
  assert 10 == Data LCLDTA(1)
  assert 0 == Data LCLDTA(2)
  Kill: LCLDTA(1)
  assert 1 == Data LCLDTA
  Kill: LCLDTA
  assert 0 == Data LCLDTA


proc testLocalIndirection() =
  var name = "LCLIND"
  Kill @name
  Set: @name = "via indirection"
  assert "via indirection" == Get @name
  assert 1 == Data @name

  Set: @name(1) = 1
  assert "1" == Get LCLIND(1)
  assert "1" == Get @name(1)

  name = "LCLIND(1)"
  assert "1" == Get @name


test "Basics": testLocalBasics()
test "Subscript forms": testLocalSubscriptForms()
test "Conversions": testLocalConversions()
test "Namespace": testLocalGlobalNamespace()
test "Data": testLocalData()
test "Indirection": testLocalIndirection()