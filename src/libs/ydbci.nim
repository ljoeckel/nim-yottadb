## Full support for the YottaDB Call-In interface.
##
## `ydb_ci()`/`ydb_cip()` are C variadic functions. Calling them directly from
## Nim would depend on the platform's varargs ABI (float promotion, 32-bit
## splitting of 64-bit values, ARM register alignment, ...). YottaDB therefore
## exports `ydb_call_variadic_plist_func()`, which takes a `gparam_list` and
## drives the variadic function for language wrappers. This module uses that.
##
## The module covers every type and direction allowed by a call-in table:
##
##   I/IO/O   ydb_int_t, ydb_uint_t, ydb_long_t, ydb_ulong_t, ydb_int64_t,
##            ydb_uint64_t, ydb_float_t, ydb_double_t
##   I/IO/O   ydb_char_t*, ydb_string_t*, ydb_buffer_t*
##   I only   the same numeric types by value
##   return   pointer types and void
##
## Example (m/callm.ci: `ciReturnInt : ydb_int_t* ciReturnInt^callm(I:ydb_int_t, I:ydb_int_t)`):
##
##   var result: ydb_int_t
##   ciCheck ciCallRet("ciReturnInt", ciIntPtr(result), ciInt(20), ciInt(22))
##   assert result == 42
##
## Output strings use `ydb_buffer_t*` (recommended) or `ydb_string_t*`:
##
##   var out = newYdbBuffer(256)
##   ciCheck ciCallRet("ciReturnBuf", ciBuf(out), ciBuf(newYdbBuffer("abc")))
##   assert out.value == "abc!"
##
## The *return value* of a non-void M routine is the first variadic argument
## after the routine name, exactly as in C. Use `ciCallRet`/`ciCipRet` for that.

import std/[macros]

import libs/libydb
import libs/ydbtypes
import libs/ydberror

type
  YdbCiKind* = enum
    ydbCiInt, ydbCiUint, ydbCiLong, ydbCiUlong,
    ydbCiInt64, ydbCiUint64, ydbCiFloat, ydbCiDouble,
    ydbCiIntPtr, ydbCiUintPtr, ydbCiLongPtr, ydbCiUlongPtr,
    ydbCiInt64Ptr, ydbCiUint64Ptr, ydbCiFloatPtr, ydbCiDoublePtr,
    ydbCiCharPtr, ydbCiStringPtr, ydbCiBufferPtr

  YdbString* = ref object
    ## Backing storage for a `ydb_string_t*` argument.
    ## `newYdbString(capacity)` is for O/IO output; `ciStr(string)` for input.
    data*: string
    ydb*: ydb_string_t

  YdbBuffer* = ref object
    ## Backing storage for a `ydb_buffer_t*` argument (recommended for O/IO
    ## strings because it carries both allocation size and used length).
    data*: string
    ydb*: ydb_buffer_t

  YdbCharArray* = ref object
    ## Backing storage for a `ydb_char_t*` argument. Note that `ydb_char_t*`
    ## output is null-terminated and has no bounds checking.
    data*: string
    cstr*: cstring

  YdbCiParam* = ref object
    ## One typed call-in argument. Create it with the `ci*` constructors.
    ## A ref object keeps the owned string/buffer storage alive until the
    ## macro-generated (or dynamic) call has returned.
    kind: YdbCiKind
    i32: ydb_int_t
    u32: ydb_uint_t
    lng: ydb_long_t
    ulng: ydb_ulong_t
    i64: ydb_int64_t
    u64: ydb_uint64_t
    f64: ydb_double_t
    p: pointer
    holdStr: YdbString
    holdBuf: YdbBuffer
    holdChars: YdbCharArray

  YdbCallIn* = ref object
    ## Cached `ci_name_descriptor` for the faster `ydb_cip()` entry point.
    name*: string
    desc*: ci_name_descriptor

  FnUnion {.union.} = object
    p: pointer
    f: ydb_vplist_func

# Direct C-ABI variadic entry points (`ydb_ci_v` etc.) live in libydb.
# `ydb_call_variadic_plist_func` cannot transport by-value float/double: the C
# ABI passes those in floating-point registers, while the plist only carries
# integer/pointer words. A direct variadic call lets the C compiler apply the
# correct variadic ABI for every type.

# ---------------------------------------------------------------------------
# String / buffer helpers
# ---------------------------------------------------------------------------

proc newYdbString*(capacity: int = 1024): YdbString =
  ## Allocate a `ydb_string_t` buffer of `capacity` bytes (for O/IO params).
  let cap = max(capacity, 1)
  result = YdbString()
  result.data = newString(cap)
  result.ydb.length = culong(max(capacity, 0))
  result.ydb.address = cast[cstring](addr result.data[0])

proc setValue*(s: YdbString; value: string) =
  ## Set the input value (and reset `length`) of a `ydb_string_t` buffer.
  if value.len > s.data.len:
    s.data = newString(value.len)
    s.ydb.address = cast[cstring](addr s.data[0])
  if value.len > 0:
    copyMem(addr s.data[0], unsafeAddr value[0], value.len)
  s.ydb.length = culong(value.len)

proc newYdbString*(value: string): YdbString =
  ## Create an input `ydb_string_t` from `value` (binary safe, length explicit).
  result = newYdbString(max(value.len, 1))
  result.setValue(value)

func value*(s: YdbString): string =
  ## Bytes returned by YottaDB (`length` may be capacity for unused O params).
  if s.isNil or s.data.len == 0: return ""
  let n = min(int(s.ydb.length), s.data.len)
  result = s.data[0 ..< n]

proc newYdbBuffer*(capacity: int = 256): YdbBuffer =
  ## Allocate an output `ydb_buffer_t` with `len_alloc = capacity`.
  let cap = max(capacity, 1)
  result = YdbBuffer()
  result.data = newString(cap)
  result.ydb.len_alloc = cuint(max(capacity, 0))
  result.ydb.len_used = 0
  result.ydb.buf_addr = cast[cstring](addr result.data[0])

proc setValue*(b: YdbBuffer; value: string) =
  ## Set the input value used by an I/IO `ydb_buffer_t`.
  if value.len > b.data.len:
    b.data = newString(value.len)
    b.ydb.buf_addr = cast[cstring](addr b.data[0])
    b.ydb.len_alloc = cuint(value.len)
  if value.len > 0:
    copyMem(addr b.data[0], unsafeAddr value[0], value.len)
  b.ydb.len_used = cuint(value.len)

proc newYdbBuffer*(value: string; capacity: int = 0): YdbBuffer =
  ## Allocate a `ydb_buffer_t` with `value` as input (`len_used = value.len`).
  let cap = max(capacity, max(value.len, 1))
  result = YdbBuffer()
  result.data = newString(cap)
  result.ydb.len_alloc = cuint(cap)
  result.ydb.len_used = 0
  result.ydb.buf_addr = cast[cstring](addr result.data[0])
  result.setValue(value)

func value*(b: YdbBuffer): string =
  ## Bytes returned by YottaDB.
  if b.isNil or b.data.len == 0: return ""
  let n = min(int(b.ydb.len_used), b.data.len)
  result = b.data[0 ..< n]

proc newYdbCharArray*(capacity: int = 1024): YdbCharArray =
  ## Allocate a null-terminated output buffer for `ydb_char_t*`.
  let cap = max(capacity, 1)
  result = YdbCharArray()
  result.data = newString(cap)
  result.cstr = cast[cstring](addr result.data[0])

proc newYdbCharArray*(value: string): YdbCharArray =
  ## Create a null-terminated input buffer for `ydb_char_t*`.
  result = YdbCharArray()
  result.data = newString(value.len + 1)
  if value.len > 0:
    copyMem(addr result.data[0], unsafeAddr value[0], value.len)
  result.cstr = cast[cstring](addr result.data[0])

func value*(c: YdbCharArray): string =
  ## Bytes up to the first NUL (or the buffer end).
  if c.isNil: return ""
  for i in 0 ..< c.data.len:
    if c.data[i] == '\0': break
    result.add c.data[i]

# ---------------------------------------------------------------------------
# Argument constructors
# ---------------------------------------------------------------------------

func ciInt*(v: ydb_int_t): YdbCiParam =
  ## I:ydb_int_t (32-bit signed, by value)
  YdbCiParam(kind: ydbCiInt, i32: v)

func ciUint*(v: ydb_uint_t): YdbCiParam =
  ## I:ydb_uint_t (32-bit unsigned, by value)
  YdbCiParam(kind: ydbCiUint, u32: v)

func ciLong*(v: ydb_long_t): YdbCiParam =
  ## I:ydb_long_t (C long, by value)
  YdbCiParam(kind: ydbCiLong, lng: v)

func ciUlong*(v: ydb_ulong_t): YdbCiParam =
  ## I:ydb_ulong_t (C unsigned long, by value)
  YdbCiParam(kind: ydbCiUlong, ulng: v)

func ciInt64*(v: ydb_int64_t): YdbCiParam =
  ## I:ydb_int64_t (by value)
  YdbCiParam(kind: ydbCiInt64, i64: v)

func ciUint64*(v: ydb_uint64_t): YdbCiParam =
  ## I:ydb_uint64_t (by value)
  YdbCiParam(kind: ydbCiUint64, u64: v)

func ciFloat*(v: ydb_float_t): YdbCiParam =
  ## I:ydb_float_t (passed as promoted double, as YottaDB expects)
  YdbCiParam(kind: ydbCiFloat, f64: ydb_double_t(v))

func ciDouble*(v: ydb_double_t): YdbCiParam =
  ## I:ydb_double_t (by value)
  YdbCiParam(kind: ydbCiDouble, f64: v)

func ciIntPtr*(v: var ydb_int_t): YdbCiParam =
  ## ydb_int_t* for I, O or IO (direction comes from the call-in table).
  YdbCiParam(kind: ydbCiIntPtr, p: cast[pointer](addr v))

func ciUintPtr*(v: var ydb_uint_t): YdbCiParam =
  YdbCiParam(kind: ydbCiUintPtr, p: cast[pointer](addr v))

func ciLongPtr*(v: var ydb_long_t): YdbCiParam =
  YdbCiParam(kind: ydbCiLongPtr, p: cast[pointer](addr v))

func ciUlongPtr*(v: var ydb_ulong_t): YdbCiParam =
  YdbCiParam(kind: ydbCiUlongPtr, p: cast[pointer](addr v))

func ciInt64Ptr*(v: var ydb_int64_t): YdbCiParam =
  YdbCiParam(kind: ydbCiInt64Ptr, p: cast[pointer](addr v))

func ciUint64Ptr*(v: var ydb_uint64_t): YdbCiParam =
  YdbCiParam(kind: ydbCiUint64Ptr, p: cast[pointer](addr v))

func ciFloatPtr*(v: var ydb_float_t): YdbCiParam =
  YdbCiParam(kind: ydbCiFloatPtr, p: cast[pointer](addr v))

func ciDoublePtr*(v: var ydb_double_t): YdbCiParam =
  YdbCiParam(kind: ydbCiDoublePtr, p: cast[pointer](addr v))

func ciChar*(s: string): YdbCiParam =
  ## I:ydb_char_t* from a null-terminated Nim string.
  let buf = newYdbCharArray(s)
  YdbCiParam(kind: ydbCiCharPtr, p: cast[pointer](buf.cstr), holdChars: buf)

func ciChar*(buf: YdbCharArray): YdbCiParam =
  ## ydb_char_t* backed by `buf` (I, O or IO).
  YdbCiParam(kind: ydbCiCharPtr, p: cast[pointer](buf.cstr), holdChars: buf)

func ciStr*(s: string): YdbCiParam =
  ## I:ydb_string_t* from a Nim string. Embedded NULs are preserved.
  let buf = newYdbString(s)
  YdbCiParam(kind: ydbCiStringPtr, p: cast[pointer](addr buf.ydb), holdStr: buf)

func ciStr*(buf: YdbString): YdbCiParam =
  ## ydb_string_t* backed by `buf` (I, O or IO).
  YdbCiParam(kind: ydbCiStringPtr, p: cast[pointer](addr buf.ydb), holdStr: buf)

func ciBuf*(buf: YdbBuffer): YdbCiParam =
  ## ydb_buffer_t* backed by `buf` (I, O or IO).
  YdbCiParam(kind: ydbCiBufferPtr, p: cast[pointer](addr buf.ydb), holdBuf: buf)

# Accessors used by the `ciCallC` macro to pass the stored value with the exact
# C type expected by the variadic function. `YdbCiParam` is a ref object, so
# copying the reference does not copy or move the owned storage.
func ciParamInt*(p: YdbCiParam): cint = p.i32
func ciParamUint*(p: YdbCiParam): cuint = p.u32
func ciParamLong*(p: YdbCiParam): clong = p.lng
func ciParamUlong*(p: YdbCiParam): culong = p.ulng
func ciParamInt64*(p: YdbCiParam): int64 = p.i64
func ciParamUint64*(p: YdbCiParam): uint64 = p.u64
func ciParamFloat*(p: YdbCiParam): cdouble = p.f64
func ciParamPointer*(p: YdbCiParam): pointer = p.p

# ---------------------------------------------------------------------------
# gparam_list packing
# ---------------------------------------------------------------------------

proc plistTooLong() {.noinline.} =
  raise newException(YdbError,
    "Too many call-in arguments (max " & $MAX_GPARAM_LIST_ARGS & " words)")

proc addWord(pl: var gparam_list; word: uint) =
  if pl.n >= MAX_GPARAM_LIST_ARGS: plistTooLong()
  pl.arg[pl.n] = cast[pointer](word)
  inc pl.n

proc addPtr(pl: var gparam_list; p: pointer) =
  if pl.n >= MAX_GPARAM_LIST_ARGS: plistTooLong()
  pl.arg[pl.n] = p
  inc pl.n

proc add64(pl: var gparam_list; value: uint64) =
  ## Push a 64-bit value; on 32-bit platforms it occupies two slots in the
  ## correct endian order. 32-bit ARM requires an even/odd register pair for
  ## the first four register arguments.
  when sizeof(pointer) == 8:
    pl.addWord(uint(value))
  else:
    when cpuEndian == littleEndian:
      when defined(arm):
        if (pl.n and 1) == 1 and pl.n < 4:
          pl.addWord(0)
      pl.addWord(uint(value and 0xFFFF_FFFF'u64))
      pl.addWord(uint(value shr 32))
    else:
      pl.addWord(uint(value shr 32))
      pl.addWord(uint(value and 0xFFFF_FFFF'u64))

proc addParam(pl: var gparam_list; p: YdbCiParam) =
  if p.isNil:
    raise newException(YdbError, "nil YdbCiParam passed to a call-in")
  case p.kind
  of ydbCiInt:    pl.addWord(uint(cast[uint32](p.i32)))
  of ydbCiUint:   pl.addWord(uint(p.u32))
  of ydbCiLong:
    when sizeof(ydb_long_t) == 8:
      pl.add64(cast[uint64](p.lng))
    else:
      pl.addWord(uint(cast[uint32](p.lng)))
  of ydbCiUlong:
    when sizeof(ydb_ulong_t) == 8:
      pl.add64(cast[uint64](p.ulng))
    else:
      pl.addWord(uint(cast[uint32](p.ulng)))
  of ydbCiInt64:  pl.add64(cast[uint64](p.i64))
  of ydbCiUint64: pl.add64(p.u64)
  of ydbCiFloat, ydbCiDouble:
    raise newException(YdbError,
      "By-value ydb_float_t/ydb_double_t cannot be passed through " &
      "ydb_call_variadic_plist_func (the C ABI uses floating-point " &
      "registers). Use ciCallC or a pointer parameter " &
      "(I:ydb_float_t*/I:ydb_double_t*) instead.")
  of ydbCiIntPtr, ydbCiUintPtr, ydbCiLongPtr, ydbCiUlongPtr,
     ydbCiInt64Ptr, ydbCiUint64Ptr, ydbCiFloatPtr, ydbCiDoublePtr,
     ydbCiCharPtr, ydbCiStringPtr, ydbCiBufferPtr:
    pl.addPtr(p.p)

func toVplistFunc(p: pointer): ydb_vplist_func =
  var u: FnUnion
  u.p = p
  u.f

proc ciCallRaw(vpfunc: pointer; pl: var gparam_list): cint =
  if pl.n > MAX_GPARAM_LIST_ARGS:
    plistTooLong()
  ydb_call_variadic_plist_func(toVplistFunc(vpfunc), addr pl)

# ---------------------------------------------------------------------------
# Invocation
# ---------------------------------------------------------------------------

proc ciCString(s: string): cstring =
  let n = s.len
  let p = cast[ptr UncheckedArray[char]](alloc0(n + 1))
  if n > 0:
    copyMem(addr p[0], unsafeAddr s[0], n)
  cast[cstring](p)

proc ciMessage*(status: cint): string =
  ## Text for a call-in status code ("" for YDB_OK). Uses the pure status
  ## lookup so it never mixes Simple API and SimpleThreadAPI calls.
  if status == YDB_OK: return ""
  if status < 0:
    return $status & ", " & getYdbError(status.int)
  result = "YottaDB status " & $status

proc ciCheck*(status: cint) =
  ## Raise `YdbError` for a negative status code.
  if status < 0:
    raise newException(YdbError, ciMessage(status))

proc ciCall*(name: string; params: varargs[YdbCiParam]): cint =
  ## Call a routine from the active call-in table. Returns the raw YDB status.
  ## The routine's return-value pointer (if not void) must be the first param.
  let cname = ciCString(name)
  defer: dealloc(cast[pointer](cname))
  var pl: gparam_list
  pl.addPtr(cast[pointer](cname))
  for p in params: pl.addParam(p)
  ciCallRaw(cast[pointer](libydb.ydb_ci), pl)

proc ciCallRet*(name: string; retval: YdbCiParam;
                params: varargs[YdbCiParam]): cint =
  ## Like `ciCall`, with an explicit return-value pointer passed first.
  var all = newSeqOfCap[YdbCiParam](params.len + 1)
  all.add retval
  for p in params: all.add p
  ciCall(name, all)

# Threaded (`_t`) variants -------------------------------------------------

type CiErrBuf = ref object
  data: string
  ydb: ydb_buffer_t

var ciErrBuf {.threadvar.}: CiErrBuf

proc ciErrBuffer(): ptr ydb_buffer_t =
  if ciErrBuf.isNil:
    ciErrBuf = CiErrBuf(data: newString(YDB_MAX_ERRORMSG))
    ciErrBuf.ydb.len_alloc = cuint(ciErrBuf.data.len)
    ciErrBuf.ydb.len_used = 0
    ciErrBuf.ydb.buf_addr = cast[cstring](addr ciErrBuf.data[0])
  addr ciErrBuf.ydb

proc ciCallT*(tptoken: uint64; errstr: ptr ydb_buffer_t; name: string;
              params: varargs[YdbCiParam]): cint =
  let cname = ciCString(name)
  defer: dealloc(cast[pointer](cname))
  var pl: gparam_list
  pl.add64(tptoken)
  pl.addPtr(cast[pointer](errstr))
  pl.addPtr(cast[pointer](cname))
  for p in params: pl.addParam(p)
  ciCallRaw(cast[pointer](libydb.ydb_ci_t), pl)

proc ciCallT*(name: string; params: varargs[YdbCiParam]): cint =
  ## Threaded call using the transaction token of the current transaction and
  ## the module's per-thread error buffer.
  ciCallT(TPTOKEN, ciErrBuffer(), name, params)

proc ciCallTRet*(tptoken: uint64; errstr: ptr ydb_buffer_t; name: string;
                 retval: YdbCiParam; params: varargs[YdbCiParam]): cint =
  var all = newSeqOfCap[YdbCiParam](params.len + 1)
  all.add retval
  for p in params: all.add p
  ciCallT(tptoken, errstr, name, all)

proc ciCallTRet*(name: string; retval: YdbCiParam;
                 params: varargs[YdbCiParam]): cint =
  ciCallTRet(TPTOKEN, ciErrBuffer(), name, retval, params)

# `ydb_cip`: cached routine lookup ----------------------------------------

proc newYdbCallIn*(name: string): YdbCallIn =
  ## Create a reusable descriptor for `ciCip`.
  result = YdbCallIn(name: name)
  result.desc.handle = nil
  result.desc.rtn_name.length = culong(name.len)
  if name.len > 0:
    result.desc.rtn_name.address = cast[cstring](unsafeAddr result.name[0])

proc ciCip*(ci: YdbCallIn; params: varargs[YdbCiParam]): cint =
  ## Faster repeated calls through a `YdbCallIn` descriptor.
  var pl: gparam_list
  pl.addPtr(cast[pointer](addr ci.desc))
  for p in params: pl.addParam(p)
  ciCallRaw(cast[pointer](libydb.ydb_cip), pl)

proc ciCipRet*(ci: YdbCallIn; retval: YdbCiParam;
               params: varargs[YdbCiParam]): cint =
  var all = newSeqOfCap[YdbCiParam](params.len + 1)
  all.add retval
  for p in params: all.add p
  ciCip(ci, all)

proc ciCipT*(tptoken: uint64; errstr: ptr ydb_buffer_t; ci: YdbCallIn;
             params: varargs[YdbCiParam]): cint =
  var pl: gparam_list
  pl.add64(tptoken)
  pl.addPtr(cast[pointer](errstr))
  pl.addPtr(cast[pointer](addr ci.desc))
  for p in params: pl.addParam(p)
  ciCallRaw(cast[pointer](libydb.ydb_cip_t), pl)

proc ciCipT*(ci: YdbCallIn; params: varargs[YdbCiParam]): cint =
  ciCipT(TPTOKEN, ciErrBuffer(), ci, params)

proc ciCipTRet*(tptoken: uint64; errstr: ptr ydb_buffer_t; ci: YdbCallIn;
                retval: YdbCiParam; params: varargs[YdbCiParam]): cint =
  var all = newSeqOfCap[YdbCiParam](params.len + 1)
  all.add retval
  for p in params: all.add p
  ciCipT(tptoken, errstr, ci, all)

proc ciCipTRet*(ci: YdbCallIn; retval: YdbCiParam;
                params: varargs[YdbCiParam]): cint =
  ciCipTRet(TPTOKEN, ciErrBuffer(), ci, retval, params)

# Call-in table management / introspection --------------------------------

proc ciGetInfo*(name: string): ci_parm_type =
  ## Input/output bit masks of an entry in the active call-in table.
  let cname = ciCString(name)
  defer: dealloc(cast[pointer](cname))
  let rc = libydb.ydb_ci_get_info(cname, addr result)
  if rc < 0:
    raise newException(YdbError, ciMessage(rc))

proc ciGetInfoT*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                 name: string): ci_parm_type =
  let cname = ciCString(name)
  defer: dealloc(cast[pointer](cname))
  let rc = libydb.ydb_ci_get_info_t(tptoken, errstr, cname, addr result)
  if rc < 0:
    raise newException(YdbError, ciMessage(rc))

proc ciTabOpen*(fname: string): uint =
  ## Open a call-in table and return its handle.
  let cname = ciCString(fname)
  defer: dealloc(cast[pointer](cname))
  let rc = libydb.ydb_ci_tab_open(cname, addr result)
  if rc < 0:
    raise newException(YdbError, ciMessage(rc))

proc ciTabOpenT*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                 fname: string): uint =
  let cname = ciCString(fname)
  defer: dealloc(cast[pointer](cname))
  let rc = libydb.ydb_ci_tab_open_t(tptoken, errstr, cname, addr result)
  if rc < 0:
    raise newException(YdbError, ciMessage(rc))

proc ciTabSwitch*(newHandle: uint): uint =
  ## Switch the active call-in table; returns the previous handle.
  ## `0` switches back to the default table (`ydb_ci`).
  let rc = libydb.ydb_ci_tab_switch(newHandle, addr result)
  if rc < 0:
    raise newException(YdbError, ciMessage(rc))

proc ciTabSwitchT*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                   newHandle: uint): uint =
  let rc = libydb.ydb_ci_tab_switch_t(tptoken, errstr, newHandle, addr result)
  if rc < 0:
    raise newException(YdbError, ciMessage(rc))

# ---------------------------------------------------------------------------
# Direct variadic calls (full type support, including by-value float/double)
# ---------------------------------------------------------------------------
# Usage is the same as `ciCall`, but the argument list is generated at compile
# time and passed through the C compiler's variadic ABI:
#
#   ciCheck ciCallC("ciFloatArgs", ciFloat(1.25), ciDouble(2.5),
#                   ciFloatPtr(f), ciDoublePtr(d))
#
# The routine's return-value pointer (if not void) is the first parameter.

proc ciDescriptorPtr(ci: YdbCallIn): pointer =
  cast[pointer](addr ci.desc)

func ciArgAccessor(n: NimNode): tuple[accessor, ctype: string] =
  ## Map a `ci*` constructor call to its accessor and the C type to pass to the
  ## variadic function. "" means: pass the argument unchanged.
  if n.kind == nnkCall and n.len == 2 and n[0].kind in {nnkIdent, nnkSym}:
    case n[0].strVal
    of "ciInt":    return ("ciParamInt", "cint")
    of "ciUint":   return ("ciParamUint", "cuint")
    of "ciLong":   return ("ciParamLong", "clong")
    of "ciUlong":  return ("ciParamUlong", "culong")
    of "ciInt64":  return ("ciParamInt64", "int64")
    of "ciUint64": return ("ciParamUint64", "uint64")
    of "ciFloat", "ciDouble": return ("ciParamFloat", "cdouble")
    of "ciIntPtr", "ciUintPtr", "ciLongPtr", "ciUlongPtr",
       "ciInt64Ptr", "ciUint64Ptr", "ciFloatPtr", "ciDoublePtr",
       "ciChar", "ciStr", "ciBuf":
      return ("ciParamPointer", "")
    else:
      return ("", "")
  ("", "")

proc mapCiArg(orig, tmp: NimNode): NimNode =
  let (accessor, ctype) = ciArgAccessor(orig)
  if accessor.len == 0:
    return tmp                     # raw expression: pass as-is
  result = newCall(ident(accessor), tmp)
  if ctype.len > 0:
    result = newCall(ident(ctype), result)

proc buildCiCall(funcSym: NimNode; prefix: seq[NimNode];
                 params: NimNode): NimNode =
  ## Emit
  ##   block:
  ##     let arg0 = ciInt(...)      # keeps owned buffers alive over the call
  ##     ...
  ##     funcSym(prefix..., cint(ciParamInt(arg0)), ...)
  var body = newStmtList()
  var call = newCall(funcSym)
  for pre in prefix:
    call.add pre
  for p in params:
    let tmp = genSym(nskVar, "ciArg")
    body.add newVarStmt(tmp, p)    # evaluate constructor exactly once
    call.add mapCiArg(p, tmp)
  body.add call
  result = newTree(nnkBlockExpr, newEmptyNode(), body)

macro ciCallC*(name: untyped; params: varargs[untyped]): untyped =
  ## Direct C-ABI call to `ydb_ci` supporting every parameter type.
  result = buildCiCall(bindSym"ydb_ci_v",
                       @[newCall(bindSym"cstring", name)], params)

macro ciCallCT*(name: untyped; params: varargs[untyped]): untyped =
  ## Direct C-ABI call to `ydb_ci_t` (SimpleThreadAPI).
  result = buildCiCall(bindSym"ydb_ci_t_v",
                       @[bindSym"TPTOKEN", newCall(bindSym"ciErrBuffer"),
                         newCall(bindSym"cstring", name)], params)

macro ciCipC*(ci: untyped; params: varargs[untyped]): untyped =
  ## Direct C-ABI call to `ydb_cip` with a cached descriptor.
  result = buildCiCall(bindSym"ydb_cip_v",
                       @[newCall(bindSym"ciDescriptorPtr", ci)], params)

macro ciCipCT*(ci: untyped; params: varargs[untyped]): untyped =
  ## Direct C-ABI call to `ydb_cip_t` (SimpleThreadAPI).
  result = buildCiCall(bindSym"ydb_cip_t_v",
                       @[bindSym"TPTOKEN", newCall(bindSym"ciErrBuffer"),
                         newCall(bindSym"ciDescriptorPtr", ci)], params)

macro ciCallAnyC*(name: untyped; params: varargs[untyped]): untyped =
  ## Direct C-ABI call using the API family matching `--threads`.
  if compileOption("threads"):
    result = buildCiCall(bindSym"ydb_ci_t_v",
                         @[bindSym"TPTOKEN", newCall(bindSym"ciErrBuffer"),
                           newCall(bindSym"cstring", name)], params)
  else:
    result = buildCiCall(bindSym"ydb_ci_v",
                         @[newCall(bindSym"cstring", name)], params)

macro ciCipAnyC*(ci: untyped; params: varargs[untyped]): untyped =
  ## Direct C-ABI cached call using the API family matching `--threads`.
  if compileOption("threads"):
    result = buildCiCall(bindSym"ydb_cip_t_v",
                         @[bindSym"TPTOKEN", newCall(bindSym"ciErrBuffer"),
                           newCall(bindSym"ciDescriptorPtr", ci)], params)
  else:
    result = buildCiCall(bindSym"ydb_cip_v",
                         @[newCall(bindSym"ciDescriptorPtr", ci)], params)
