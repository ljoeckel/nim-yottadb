import std/[os, strutils, unittest]
import yottadb

# Full Call-In coverage. Uses the fixtures in m/callm.ci + m/callm.m. The test
# configures ydb_ci/ydb_routines for this process only; it skips itself when
# YottaDB or the fixtures are unavailable.

# YottaDB does not allow mixing the Simple API and SimpleThreadAPI in one
# process. Use the same family as the rest of the library: `_t` with threads,
# plain otherwise. The nimble test task runs this file in both modes.
proc ciCallAny(name: string; params: varargs[YdbCiParam]): cint =
  when compileOption("threads"): ciCallT(name, params)
  else: ciCall(name, params)

proc ciCallRetAny(name: string; retval: YdbCiParam;
                  params: varargs[YdbCiParam]): cint =
  when compileOption("threads"): ciCallTRet(name, retval, params)
  else: ciCallRet(name, retval, params)

proc ciGetInfoAny(name: string): ci_parm_type =
  when compileOption("threads"): ciGetInfoT(TPTOKEN, nil, name)
  else: ciGetInfo(name)

proc prepareEnvironment(): bool =
  if getEnv("ydb_dist").len == 0:
    echo "YottaDB environment (ydb_dist) not set. *** Test ignored ***"
    return false

  let here = currentSourcePath().parentDir()          # src/tests
  let mdir = here.parentDir().parentDir() / "m"        # <repo>/m
  let ciFile = mdir / "callm.ci"
  if not fileExists(ciFile) or not fileExists(mdir / "callm.m"):
    echo "Call-in fixtures not found in ", mdir, ". *** Test ignored ***"
    return false

  # Set the fixtures *before* the first YottaDB call in this process.
  putEnv("ydb_ci", ciFile)
  let routines = getEnv("ydb_routines")
  if not routines.contains(mdir):
    putEnv("ydb_routines", mdir & " " & routines)

  # Probe: depending on the environment the M routine may be unavailable.
  var a, b: ydb_int_t
  let rc = ciCallAnyC("ciReturnInt", ciIntPtr(a), ciInt(1), ciInt(2))
  if rc != YDB_OK:
    echo "Typed call-in fixtures unavailable: ", ciMessage(rc),
         ". *** Test ignored ***"
    return false
  true


proc testReturnValue() =
  var r: ydb_int_t
  ciCheck ciCallAnyC("ciReturnInt", ciIntPtr(r), ciInt(20), ciInt(22))
  check r == 42

  # threaded / plain entry point (whichever family this build uses)
  r = 0
  when compileOption("threads"):
    ciCheck ciCallTRet("ciReturnInt", ciIntPtr(r), ciInt(1), ciInt(2))
  else:
    ciCheck ciCallRet("ciReturnInt", ciIntPtr(r), ciInt(1), ciInt(2))
  check r == 3

  # cached descriptor (ydb_cip / ydb_cip_t)
  let ci = newYdbCallIn("ciReturnInt")
  r = 0
  when compileOption("threads"):
    ciCheck ciCipTRet(ci, ciIntPtr(r), ciInt(3), ciInt(4))
  else:
    ciCheck ciCipRet(ci, ciIntPtr(r), ciInt(3), ciInt(4))
  check r == 7
  r = 0
  when compileOption("threads"):
    ciCheck ciCipTRet(ci, ciIntPtr(r), ciInt(5), ciInt(6))
  else:
    ciCheck ciCipRet(ci, ciIntPtr(r), ciInt(5), ciInt(6))
  check r == 11

  # direct C-ABI call through the cached descriptor
  r = 0
  ciCheck ciCipAnyC(ci, ciIntPtr(r), ciInt(7), ciInt(8))
  check r == 15


proc testByValueArguments() =
  var buf = newYdbBuffer(256)
  ciCheck ciCallAnyC("ciInNums",
                 ciInt(-123),
                 ciUint(4294967295'u32),
                 ciLong(ydb_long_t(-123456789012345678)),
                 ciUlong(ydb_ulong_t(123456789012345678)),
                 ciInt64(-42),
                 ciUint64(42),
                 ciBuf(buf))
  check buf.value == "-123,4294967295,-123456789012345678,123456789012345678,-42,42"

  # ydb_float_t is passed as a promoted double; ydb_double_t as-is
  var f: ydb_float_t
  var d: ydb_double_t
  ciCheck ciCallAnyC("ciFloatArgs", ciFloat(1.25), ciDouble(2.5),
                 ciFloatPtr(f), ciDoublePtr(d))
  check f == 2.5
  check d == 5.0


proc testStringArguments() =
  # ydb_string_t* input + output
  var outStr = newYdbString(64)
  ciCheck ciCallAnyC("ciOutStr", ciStr("abc"), ciStr(outStr))
  check outStr.value == "abc-out"

  # ... and as a return value
  var retStr = newYdbString(64)
  ciCheck ciCallAnyC("ciReturnStr", ciStr(retStr), ciStr("Nim"))
  check retStr.value == "Hello Nim"

  # ydb_buffer_t* input + return
  var retBuf = newYdbBuffer(64)
  ciCheck ciCallAnyC("ciReturnBuf", ciBuf(retBuf), ciBuf(newYdbBuffer("XYZ")))
  check retBuf.value == "XYZ!"

  # ydb_char_t* input + return (null terminated)
  var chars = newYdbCharArray(64)
  ciCheck ciCallAnyC("ciReturnChars", ciChar(chars), ciChar("abc"))
  check chars.value == "chars:abc"

  # ydb_string_t* keeps embedded NULs
  var n: ydb_int_t
  ciCheck ciCallAnyC("ciBinaryLen", ciStr("a\0b"), ciIntPtr(n))
  check n == 3


proc testMixedDirections() =
  # I ydb_string_t*, I ydb_long_t, I ydb_double_t, O ydb_buffer_t*, IO ydb_long_t*
  var io: ydb_long_t = 5
  var buf = newYdbBuffer(64)
  ciCheck ciCallAnyC("ciEcho", ciStr("abc"), ciLong(7), ciDouble(1.5),
                 ciBuf(buf), ciLongPtr(io))
  check buf.value == "abc|7|1.5"
  check io == 6


proc testOutputTypes() =
  var i: ydb_int_t
  var u: ydb_uint_t
  var l: ydb_long_t
  var ul: ydb_ulong_t
  var i64: ydb_int64_t
  var u64: ydb_uint64_t
  var f: ydb_float_t
  var d: ydb_double_t
  var buf = newYdbBuffer(64)

  ciCheck ciCallAnyC("ciOutTypes",
                 ciIntPtr(i), ciUintPtr(u), ciLongPtr(l), ciUlongPtr(ul),
                 ciInt64Ptr(i64), ciUint64Ptr(u64),
                 ciFloatPtr(f), ciDoublePtr(d), ciBuf(buf))
  check i == -123
  check u == 42
  check l == ydb_long_t(-123456789012345678)
  check ul == ydb_ulong_t(123456789012345678)
  check i64 == -123456789012345678
  check u64 == 123456789012345678'u64
  check f == 1.5
  check d == 3.141592653589793
  check buf.value == "outbuffer"


proc testIntrospection() =
  let info = ciGetInfoAny("ciEcho")
  # I, I, I, O, IO -> input bits 0,1,2,4; output bits 3,4
  check info.input_mask == 0b10111'u32
  check info.output_mask == 0b11000'u32

  let info2 = ciGetInfoAny("ciReturnInt")
  # ydb_int_t* return is not included in the masks; two I parameters
  check info2.input_mask == 0b11'u32
  check info2.output_mask == 0'u32


proc testTableManagement() =
  let here = currentSourcePath().parentDir()
  let ciFile = here.parentDir().parentDir() / "m" / "callm.ci"

  when compileOption("threads"):
    let handle = ciTabOpenT(TPTOKEN, nil, ciFile)
    check handle != 0
    let old = ciTabSwitchT(TPTOKEN, nil, handle)
    var r: ydb_int_t
    ciCheck ciCallTRet("ciReturnInt", ciIntPtr(r), ciInt(10), ciInt(11))
    check r == 21
    discard ciTabSwitchT(TPTOKEN, nil, old)
  else:
    let handle = ciTabOpen(ciFile)
    check handle != 0
    let old = ciTabSwitch(handle)
    var r: ydb_int_t
    ciCheck ciCallRet("ciReturnInt", ciIntPtr(r), ciInt(10), ciInt(11))
    check r == 21
    discard ciTabSwitch(old)


proc testDynamicPacking() =
  # The gparam_list path supports dynamically built argument lists. It cannot
  # carry by-value float/double (C passes those in FP registers); use ciCallC
  # or pointer parameters for those.
  var buf = newYdbBuffer(256)
  ciCheck ciCallAny("ciInNums", ciInt(1), ciUint(2), ciLong(3), ciUlong(4),
                    ciInt64(5), ciUint64(6), ciBuf(buf))
  check buf.value == "1,2,3,4,5,6"

  var r: ydb_int_t
  ciCheck ciCallRetAny("ciReturnInt", ciIntPtr(r), ciInt(40), ciInt(2))
  check r == 42

  doAssertRaises(YdbError):
    discard ciCallAny("ciFloatArgs", ciFloat(1.5))


proc testErrors() =
  let rc = ciCallAnyC("noSuchRoutine")
  check rc < 0
  check ciMessage(rc).len > 0
  doAssertRaises(YdbError):
    ciCheck(rc)


when isMainModule:
  if prepareEnvironment():
    test "return value": testReturnValue()
    test "by-value arguments": testByValueArguments()
    test "string arguments": testStringArguments()
    test "mixed directions": testMixedDirections()
    test "output types": testOutputTypes()
    test "dynamic packing": testDynamicPacking()
    test "introspection": testIntrospection()
    test "table management": testTableManagement()
    test "errors": testErrors()
