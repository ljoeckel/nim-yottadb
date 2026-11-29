The YottaDB Call-In Interface allows calling M routines from Nim. YottaDB
requires a `.ci` file with a signature per called routine, placed at the
location named by the environment variable **ydb_ci**.

nim-yottadb offers two levels of support:

* `CallM` — the original convenience macro. It passes strings (or a JSON object)
  through the `CTX` local variable and returns `RESULT`. This is sufficient when
  Nim and M exchange data through YottaDB variables.
* The typed API in `src/libs/ydbci.nim` (`ciCall*`, `ciCip*`, `ciTab*`,
  `ciGetInfo*`) — this maps **all** call-in table types and directions:
  `ydb_int_t`, `ydb_uint_t`, `ydb_long_t`, `ydb_ulong_t`, `ydb_int64_t`,
  `ydb_uint64_t`, `ydb_float_t`, `ydb_double_t`, `ydb_char_t*`,
  `ydb_string_t*`, `ydb_buffer_t*`, return values and `I`/`O`/`IO` parameters.
  It also supports `ydb_ci`, `ydb_ci_t`, `ydb_cip`, `ydb_cip_t`, call-in table
  handles and signature introspection.

YottaDB requires a .ci file to be placed on a location defined in the environment variable **ydb_ci**. 

**.profile / .bashrc**
```bash
    . /usr/local/lib/yottadb/r202/ydb_env_set
    # x86
    export ydb_ci=$HOME/.yottadb/r2.02_x86_64/r/callm.ci
    # mac arm
    export ydb_ci=$HOME/.yottadb/r2.02_aarch64/r/callm.ci
```
**callm.ci**
```bash
    method1 :   method1^callm
```
To create the M-program:
- On the command line open the yottadb-shell with **ydb**
- Edit the callm.m program with **zedit "callm"**
- Compile and link with **zlink "callm"**
- To test, run **do method1^callm** in the ydb-shell.

**callm.m**
```
    callm
        quit

    method1
        ; VAR1 can be set in nim-yottadb with
        ;    Set: VAR1()="something"
        ; Do whatever you want here in M and create
        ; variables to passback the result to nim.
        set RESULT="MyResultFromWork"
        ; RESULT will be set as local variable
        ; and can be read in nim-yottadb with
        ;    let result = Get RESULT()
        quit
```
**test_ci.nim**
```nim
proc test_ydb_ci() =
    let tm = getTime()
    Set: VAR1()=tm             # set a YottaDB variable
    ydb_ci("method1")           # call CI method
    let result = Get RESULT() # Read variable
```

---

# Typed Call-In API

The typed API is exported by `import yottadb` and implemented in
`src/libs/ydbci.nim`. See `src/tests/callin_types.nim` for a complete,
executable example; its fixtures live in `m/callm.ci` and `m/callm.m`.

## Call-in table example

```
ciReturnInt   : ydb_int_t* ciReturnInt^callm(I:ydb_int_t, I:ydb_int_t)
ciEcho        : void ciEcho^callm(I:ydb_string_t*, I:ydb_long_t, I:ydb_double_t, O:ydb_buffer_t*, IO:ydb_long_t*)
ciOutTypes    : void ciOutTypes^callm(O:ydb_int_t*, O:ydb_uint_t*, O:ydb_long_t*, O:ydb_ulong_t*, O:ydb_int64_t*, O:ydb_uint64_t*, O:ydb_float_t*, O:ydb_double_t*, O:ydb_buffer_t*)
ciReturnStr   : ydb_string_t* ciReturnStr^callm(I:ydb_string_t*)
ciBinaryLen   : void ciBinaryLen^callm(I:ydb_string_t*, O:ydb_int_t*)
```

## Argument constructors

| Constructor | Call-in type |
|-------------|--------------|
| `ciInt(v)`, `ciUint(v)`, `ciLong(v)`, `ciUlong(v)`, `ciInt64(v)`, `ciUint64(v)` | input by value |
| `ciFloat(v)`, `ciDouble(v)` | input by value (`ydb_float_t`, `ydb_double_t`) |
| `ciIntPtr(v)` … `ciDoublePtr(v)` | numeric pointer (I, O or IO) |
| `ciStr(string)` / `ciStr(ydbString)` | `ydb_string_t*` (binary safe) |
| `ciChar(string)` / `ciChar(ydbCharArray)` | `ydb_char_t*` (NUL terminated) |
| `ciBuf(ydbBuffer)` | `ydb_buffer_t*` |

Direction (`I`/`O`/`IO`) comes from the `.ci` file; the constructor only
describes the C type. Output storage lives as long as the constructor's
result.

## Calling

Use the direct variadic family when the argument list is known at compile time.
It supports every type, including by-value `float`/`double`:

```nim
# ydb_ci / ydb_ci_t: family chosen by --threads
ciCheck ciCallAnyC("ciReturnInt", ciIntPtr(r), ciInt(20), ciInt(22))

# explicit non-threaded / threaded / cached variants
ciCallC("ciReturnInt", ...)      # ydb_ci
ciCallCT("ciReturnInt", ...)     # ydb_ci_t
ciCipC(handle, ...)              # ydb_cip
ciCipCT(handle, ...)             # ydb_cip_t
ciCallAnyC("ciReturnInt", ...)   # chooses _t when compiled with --threads
ciCipAnyC(handle, ...)
```

A non-void routine's return value is the first parameter after the routine
name, exactly as in C. Use a pointer constructor for it:

```nim
var r: ydb_int_t
ciCheck ciCallAnyC("ciReturnInt", ciIntPtr(r), ciInt(20), ciInt(22))
assert r == 42

var io: ydb_long_t = 5
var buf = newYdbBuffer(256)
ciCheck ciCallAnyC("ciEcho", ciStr("abc"), ciLong(7), ciDouble(1.5),
                   ciBuf(buf), ciLongPtr(io))
assert buf.value == "abc|7|1.5"
assert io == 6
```

Output strings are read back with `.value`:

```nim
var rs = newYdbString(64)          # ydb_string_t* output: length = capacity
ciCheck ciCallAnyC("ciReturnStr", ciStr(rs), ciStr("Nim"))
assert rs.value == "Hello Nim"

var rb = newYdbBuffer(64)          # ydb_buffer_t* output (recommended)
ciCheck ciCallAnyC("ciReturnBuf", ciBuf(rb), ciBuf(newYdbBuffer("XYZ")))
assert rb.value == "XYZ!"

var chars = newYdbCharArray(64)    # ydb_char_t* (no bounds checking)
ciCheck ciCallAnyC("ciReturnChars", ciChar(chars), ciChar("abc"))
assert chars.value == "chars:abc"
```

`ydb_string_t*` preserves embedded NUL bytes:

```nim
var n: ydb_int_t
ciCheck ciCallAnyC("ciBinaryLen", ciStr("a\0b"), ciIntPtr(n))
assert n == 3
```

### Dynamically built argument lists

`ciCall`, `ciCallT`, `ciCallRet`, `ciCip`, `ciCipT`, … take
`varargs[YdbCiParam]` and pack a `gparam_list` for
`ydb_call_variadic_plist_func()`. This is useful when the number/order of
arguments is only known at runtime:

```nim
var buf = newYdbBuffer(256)
ciCheck ciCall("ciInNums", ciInt(1), ciUint(2), ciLong(3), ciUlong(4),
               ciInt64(5), ciUint64(6), ciBuf(buf))
```

> **Limitation:** the `gparam_list` path cannot transport **by-value**
> `ydb_float_t`/`ydb_double_t`. The C ABI passes those in floating-point
> registers, while a `gparam_list` only carries integer/pointer words. Use
> `ciCallC`/`ciCallAnyC` for such signatures, or declare the parameter as
> `I:ydb_float_t*`/`I:ydb_double_t*` and pass a pointer. The dynamic API raises
> a clear `YdbError` instead of passing garbage.

### Table management and introspection

```nim
let info = ciGetInfo("ciEcho")       # input_mask/output_mask
let handle = ciTabOpen("other.ci")
let old = ciTabSwitch(handle)
discard ciTabSwitch(old)             # switch back
discard ciTabSwitch(0)               # back to the ydb_ci default table
```

## Notes and limitations

* Do not mix the Simple API (`ydb_ci`, `ydb_cip`, `ydb_get`, …) and the
  SimpleThreadAPI (`ydb_ci_t`, `ydb_cip_t`, `ydb_get_st`, …) in one process.
  `ciCallAnyC`/`ciCipAnyC` follow the library convention: `_t` when compiled
  with `--threads`.
* The types in the Nim call must match the `.ci` signature; YottaDB cannot
  validate them at runtime (use `ciGetInfo` for the input/output masks).
* Use `ydb_buffer_t*` for output strings that may grow; `ydb_string_t*`
  limits output to the `length` field, and `ydb_char_t*` has no bounds check.
* Up to 32 M parameters are supported (`MAX_ACTUALS`).
* As with all YottaDB call-ins, the process must use one API family and must
  not call `exit()` before `ydb_exit()`.


