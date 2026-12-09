# DSL Statements and Expressions

## setvar / Get
```nim
Set:
    ^XX(1,2,3)=123
    ^XX(1,2,3,7)=1237
    ^XX(1,2,4)=124
    ^XX(1,2,5,9)=1259
    ^XX(1,6)=16
    ^XX("B",1)="AB"
```
Get already-converted Data (string/int/float)
```nim
let subs = @["4711", "Acct123"]
Set: ^CUST(subs) = 1500.50
var amount = Get ^CUST(subs).float
amount += 1500.50
Set: ^CUST(subs) = amount
let dbamount = Get ^CUST(subs).float  # read from db
assert dbamount == amount
```

Set with mixed variable and string subscripts
```nim
let id = 1
Set: ^X(id, "s") = "pi"
let s = Get ^X(id, "s")
assert s == "pi"
Set: ^X(id, "i") = 3
let i = Get ^X(id, "i").int
assert i == 3
Set: ^X(id, "f") = 3.1414
let f = Get ^X(id, "f").float
assert f == 3.1414
```

Set: in a loop
```nim
for id in 0..<5:
  let tm = cpuTime()
  Set: ^CUST(id, "Timestamp") = tm
  let s = Get ^CUST(id, "Timestamp").float
  assert s == tm
```

Up to 31 index levels are possible
```nim
Set: ^CUST(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,"Z")="xxx"
```

nim-yottadb supports binary Data and can handle very large record sizes (practically limited by available memory). You can read back binary Data transparently with a standard `Get`
```nim
let image = Get ^images(4711)
```

## ydb: block - `^Global(..)` without Get/Set
Inside a `ydb:` block, `^Global(subscripts)` can be used directly as a value and
as the target of `=`:

```nim
import yottadb

ydb:
  ^Customer(4711, "name") = "Lothar"     # Set: ^Customer(4711, "name") = "Lothar"
  echo ^Customer(4711, "name")           # Lothar
  let name = ^Customer(4711, "name")     # Nim variable asigned from global var 
  let n = ^Counter(4711).int             # postfixes work too
```

Indirection with `@` works the same way (`Get @var` / `Set: @var = ...`). The
name (including any subscripts) is built at runtime:

```nim
ydb:
  var cust = "^Customer(4711, name)"
  @cust = "Lothar"                       # Set: @cust = "Lothar"
  echo @cust                             # Lothar
  let id = @cust                         # let id = Get @cust
  cust = "^Customer(4711, account, 1)"
  let amount = @cust.int                 # .int after @name works too
```

Note: inside a `ydb:` block `@x` always means indirection, it is never the
Nim `@` (array/seq) operator.

A `.name` after a read is only treated as a DSL postfix when it is a *known*
postfix (`.int`, `.seqInt`, `.gzip`, ...). Any other dot access is a normal
proc/field access on the fetched value. The same applies to indexing/slicing
and to dot calls with arguments:

```nim
ydb:
  ^Customer(4711, "name") = "Lothar"
  echo ^Customer(4711, "name").len          # len(Get ^Customer(..)) -> 6
  echo Get ^Customer(4711, "name").toUpperAscii
  echo ^Customer(4711, "name")[0..2]        # (Get ^Customer(..))[0..2] -> Lot
  echo ^Customer(4711, "name").split('o')   # split(Get ^Customer(..), 'o')
```

The block is an `untyped` macro: `^Global(..)` reads are rewritten to `Get`,
and `^Global(..) = value` assignments are rewritten to `Set:`. The classic
macros (`Get`, `Set:`, `Kill`, `Data`, `Increment`, `Lock`, `QueryItr`,
`OrderItr`, ...) keep working unchanged inside the block.

Outside of a `ydb:` block, `^Global(..)` alone cannot be used: Nim has no
user-definable assignment operator, so `^Global(..) = value` can only be
re-routed while the statement is still untyped macro input.

## Get - 'default'
Get supports a `default` value:
```nim
let name = Get (^customer(123,"name"), default="<noname>")
let discount = Get (^account(123,"discount"), default=2.75).float
```
The global variable with its subscripts will be automatically created if it does not yet exist.

## Increment
Atomic Increment of a global in the database
```nim
let incrval = Increment ^CNT("TXID")
let c5 = Increment (^CNT("AUTO"), by=5)
```

## Data
Test whether a node or tree exists and whether it has descendants
```nim
Set:
    ^X(1, "A")="1.A"
    ^X(3)=3
    ^X(4)="B"
    ^X(5)="F"
    ^X(5,1)="D"
    ^X(5,2)="E"
    ^X(6)="G"
    ^X(7,3)="H"
  
var dta = Data ^X(0)
assert YdbData(dta) == YDB_DATA_UNDEF
dta = Data ^X(6)
assert YdbData(dta) == YDB_DATA_VALUE_NODESC
dta = Data ^X(5)
assert YdbData(dta) == YDB_DATA_NOVALUE_DESC
dta = Data ^X(7)
assert YdbData(dta) == YDB_DATA_VALUE_DESC
```

## Killnode
Delete a single node. If all nodes of a variable are removed, the variable itself is removed.
No descendants are removed.
```nim
Set: ^X(1)="hello"
Killnode ^X(1) # delete only this node
```

## Kill
Delete a subtree of a variable. If all nodes are removed, the variable itself is removed.
```nim
Set: ^X(1,1)="hello"
Set: ^X(1,2)="world"
let dta = Data ^X(1) # returns 10 (no Data but subtree)
Kill ^X(1)
```

## Lock
Lock up to 35 global variables at once. Other processes trying to Lock one of the globals will wait until the Lock is released or until a timeout expires.

Use `{}` to enclose multiple variables and an optional `timeout` value. An empty `{}` releases all locks.

`timeout` is specified in nanoseconds and defines how long to wait for a Lock. The default is `2147483643` nanoseconds (the value of `YDB_LOCK_TIMEOUT`). You may also specify the timeout in seconds with a decimal point; values greater than 2.147 seconds are treated as the default.

Locks are visible within each thread, and global locks affect processes on the same host.

By default, each new `Lock` operation replaces previous locks. You can add or remove a single variable from the current Lock set using `+` and `-` without releasing the other locks.
```nim
# Lock one variable at a time. This replaces previous locks
Lock localvar
Lock lclv(4711)
Lock ^globalvar
Lock ^gbl(4711)

# Lock multiple variables at once (use braces)
Lock:
  {
    ^LL("HAUS", "11"),
    ^LL("HAUS", "12"),
    ^LL("HAUS", "XX"), # not yet existent, but OK
  }
assert 3 == getLockCountFromYottaDb()
Lock: {} # release all locks
assert 0 == getLockCountFromYottaDb()

var id = 4711
# Set a timeout value in seconds
Lock { ^CNT(id), timeout=0.5 }

# Add or remove an individual Lock without releasing others
Lock +^gbl # add Lock
Lock -^gbl # remove only ^gbl from locks
Lock +lclv # add Lock for local variable
```

## Query
Traverse the global and get the next node in the collating sequence.
```nim
echo Query ^LL
# ^LL(HAUS)
echo Query ^LL("HAUS")
# ^LL(HAUS, ELEKTRIK)
```

## Query.reverse
Traverse the global backward and get the previous node in the collating sequence.
```nim
echo Query ^LL("HAUS", "ELEKTRIK", "DOSEN", "1").reverse
# ^LL(HAUS,ELEKTRIK,DOSEN)
echo Query ^LL("HAUS", "ELEKTRIK").reverse
# ^LL(HAUS)
```

## Order
Traverse the globals at a given index level.
```nim
echo Order ^LL
# HAUS
echo Order ^LL("HAUS")
# LAND
```

## Order.reverse
Traverse the globals backwards at a given index level.
```nim
echo Order ^LL("LAND").reverse
# HAUS
```

## Ranges (from -> to)
A subscript written as `from -> to` (or `from .. to`) walks a subscript level
between two **inclusive** bounds:
```nim
for key in OrderItr ^LL("HAUS", "E" -> "G"):
  echo key
  # ELEKTRIK
  # FLAECHEN

# backwards: starts at the upper bound
for key in OrderItr ^LL("HAUS", "E" -> "G").reverse:
  echo key
  # FLAECHEN
  # ELEKTRIK
```
The single-step forms return the first key of the range, `""` when the range is
empty:
```nim
echo Order ^LL("HAUS", "E" -> "G")           # ELEKTRIK
echo Order ^LL("HAUS", "E" -> "G").reverse   # FLAECHEN
echo Order ^LL("HAUS", "X" -> "Z")           # "" (nothing in range)
```
`Query` / `QueryItr` bound the same level while walking nodes:
```nim
for key in QueryItr ^LL("HAUS", "E" -> "G"):
  echo key
  # ^LL(HAUS,ELEKTRIK)
  # ^LL(HAUS,FLAECHEN)
```
Notes:
- Bounds are compared in YottaDB collation, not with Nim's string order: numeric
  subscripts sort numerically, so `^X(9 -> 11)` contains 9, 10 and 11.
- A longer key sorts after its prefix, so `"G"` as end bound excludes `"GE..."`:
  a range over prefixes uses the next prefix as end — `"F" -> "H"` covers all
  keys starting with F and G (see `src/examples/geo/geo.nim`).
- The range must be the last (walked) subscript; anything else is a compile
  error.

## QueryItr
```nim
for key in QueryItr ^LL:
  echo key
  # ^LL(HAUS)
  # ^LL(HAUS,ELEKTRIK)
  # ^LL(HAUS,ELEKTRIK,DOSEN)
  # ^LL(HAUS,ELEKTRIK,DOSEN,1)
  # ^LL(HAUS,ELEKTRIK,DOSEN,2)
```
## OrderItr
```nim
for key in OrderItr ^LL:
  echo key
  # HAUS
  # LAND
  # ORT

# a subscript addresses a node: its children are iterated
for key in OrderItr ^LL("HAUS"):
  echo key
  # ELEKTRIK
  # FLAECHEN
  # HEIZUNG

# a subscript from a variable addresses a node the same way
var house = "HAUS"
for key in OrderItr ^LL(house):
  echo key
  # ELEKTRIK
  # FLAECHEN
  # HEIZUNG

# two subscripts: the last one is a key without children, so it is the start
# point of its level
for key in OrderItr ^LL(house,"F"):
  echo key
  # FLAECHEN
  # HEIZUNG

# an explicit trailing "" iterates the children from the beginning
for key in OrderItr ^LL("HAUS",""):
  echo key
  # ELEKTRIK
  # FLAECHEN
  # HEIZUNG
```
A subscript that does not address a node (it has neither a value nor
descendants) is used as the start point of its level, like `$ORDER`:
`OrderItr ^LL("NA")` continues with `ORT` when no `NA` key exists.
## Iterator postfix
For both `Order` and `Query` there are iterators which simplify access.
With a postfix notation the value returned by the iterator can be controlled:
- .key - Return the full subscripted key (e.g. ^Customer(1,"Name"))
- .keys - Return the full key as `seq[string]` (e.g. @["1", "Name"])
- .kv - Return the key and the value as a tuple (key, value)
- .val - Return the value for the key
- .reverse - Traverse in backward direction
- .count - Return the number of entries
```nim
for key in OrderItr ^LL:
  echo key
  # HAUS
  # LAND
  # ORT

for key in OrderItr ^LL("HAUS", "").key:
  echo key
  # ^LL(HAUS,ELEKTRIK)
  # ^LL(HAUS,FLAECHEN)
  # ^LL(HAUS,HEIZUNG)

for key in OrderItr ^LL("HAUS", "ELEKTRIK", "DOSEN", "").key:
  echo key, "=", Get @key
  # ^LL(HAUS,ELEKTRIK,DOSEN,1)=Telefondose
  # ^LL(HAUS,ELEKTRIK,DOSEN,2)=Steckdose
  # ^LL(HAUS,ELEKTRIK,DOSEN,3)=IP-Dose
  # ^LL(HAUS,ELEKTRIK,DOSEN,4)=KFZ-Dose

for subs in OrderItr ^LL("HAUS", "").keys:
  echo subs
  # @["HAUS", "ELEKTRIK"]
  # @["HAUS", "FLAECHEN"]
  # @["HAUS", "HEIZUNG"]

for value in OrderItr ^LL("HAUS", "ELEKTRIK", "DOSEN", "").val:
  echo value
  # Telefondose
  # Steckdose
  # IP-Dose
  # KFZ-Dose

for key, value in OrderItr ^LL("HAUS", "ELEKTRIK", "DOSEN", "").kv:
  echo key, "=", value
  # 1=Telefondose
  # 2=Steckdose
  # 3=IP-Dose
  # 4=KFZ-Dose

for cnt in OrderItr ^LL("HAUS", "ELEKTRIK", "DOSEN", "").count:
  echo cnt
  # 4
```

## Filters (regex)
A subscript written as `rx".."` keeps only the keys matching the regular
expression. Patterns are compiled once per traversal by the `regex` package
(pure Nim, no PCRE); the matching happens in Nim, because YottaDB itself has no
regular expressions:
```nim
# keys of the walked level
for key in OrderItr ^LL(rx"^H"):
  echo key
  # HAUS

# children of a node: address the node, or use an explicit trailing ""
for key in OrderItr ^LL("HAUS", "", rx"^H"):
  echo key
  # HEIZUNG

# the single step forms return the first key that matches
echo Order ^LL("HAUS", "", rx"^F")   # FLAECHEN
echo Order ^LL("HAUS", "", rx"^X")   # "" (nothing matches)

# filters and ranges combine
for key in OrderItr ^LL("HAUS", "E" -> "I", rx"^H"):
  echo key
  # HEIZUNG

# node traversal filters the same level
for subs in QueryItr ^LL("HAUS", "", rx"^H").keys:
  echo subs
  # @["HAUS", "HEIZUNG"]
```
The pattern may also come from a `static string` constant, and `rex".."` is
accepted as spelling too:
```nim
const housePrefix = "^H"
for key in OrderItr ^LL(rx(housePrefix)):
  echo key
  # HAUS
```
Notes:
- `rx".."` must be the last subscript, or the one before a `from -> to` range.
- Matching is a search (`contains`): `rx"au"` matches `Zwickau`. Anchor with
  `^`/`$` for whole-key matches, e.g. `rx"^Z.*(au|itz)$"` (see
  `src/examples/geo/geo.nim`).
- YottaDB's own M pattern matching (`?`) is not reachable from the SimpleAPI; it
  has to run in M code, e.g. via `CallM`.

## str2zwr
Save binary Data through YottaDB's API. This API is provided for compatibility; for most modern use cases simple Set/Get can do.
```nim
let x = str2zwr("hello\9World")
assert str2zwr("hello\9World") == """"hello""_$C(9)_"""World""""
```

## zwr2str
Read back Data stored in the `str2zwr` format.
```nim
assert zwr2str(""""hello""_$C(9)_"""World"""") == "hello\9World"
```
The `str2zwr` and `zwr2str` functions exist for compatibility. The historical 1 MB record-size limit no longer applies; nim-yottadb can handle much larger records, practically limited by available memory.

# 'Get' with postfix
You can enforce an expected type when reading Data from YottaDB using a postfix. If the stored value is out of the specified type range, a `RangeDefect` is raised.
```nim
let i = Get ^global(1).int16
let f = Get ^global(4711).float32
let u = Get ^global(815).uint8
```
Supported postfixes (case-insensitive, `.Int` works too) include:
- int, int8, int16, int32, int64
- uint, uint8, uint16, uint32, uint64
- float, float32, float64
- bool

They are implemented as the exported conversions `toInt`, `toInt8`, ..., `toUint`, ...,
`toFloat`, `toFloat32`, `toFloat64` and `toBool`, which may also be called directly:
`toInt("42")`. They are deliberately *not* named `int`, `float`, ... — such names would
shadow the built-in types of every importing module.

In command form `Get` binds to the leftmost operand of the expression, so comparisons and
arithmetic need no extra parentheses:
```nim
assert Get ^counter(1).int == 42
let n = Get ^counter(1).int + 1
if Get $TRESTART.int > 0: echo "restarted"
```

# .seqStr, .seqInt, seqFloat, seqBool Postfix
Allows reading back a set of the given type.
Data must be saved as comma separated list.
```nim
var os = @[9, 5, 1]
Set: ^tmp("seq") = os
let osdb = Get ^tmp("seq").seqInt
assert osdb == os
```

# Local Variables
All methods available for globals can also be applied to local variables.

```nim
Set:
  myvar(1) = 1
  myvar("a") = "..."
  myvar(@[id, "4711"]) = "..."
  # and so on
```

Postfixes work on local variables as well:
```nim
Set: local = "42"
assert (Get local.int) == 42
assert (Get myvar(1).int8) == 1
```

# Special Variables
To read a special variable, use `Get`:
```nim
let zversion = Get $ZVERSION
echo zversion
```
Postfixes and other value operations work here too:
```nim
let restarts = Get $TRESTART.int        # getx + toInt
let first2 = Get $ZVERSION[0..1]        # slice of the read value
```
To set a special variable via the DSL use `Set:` with empty parentheses `()`:
```nim
Set: $ZMAXTPTIME() = "2"
```

# Transactions
`Transaction` supports both single-threaded and multi-threaded transactions.

For single-threaded transactions use:
```nim
let rc = Transaction:
  Set: ^AAA(1) = "transaction1"
```
If the transaction succeeds, `rc` is `YDB_OK`; if it is rolled back due to an error, `rc` is `YDB_TP_ROLLBACK`. Returning `YDB_TP_RESTART` from the transaction body requests a restart; returning `YDB_TP_ROLLBACK` aborts and rolls back the transaction.

YottaDB detects concurrent changes to underlying blocks and will retry the transaction (re-running the code block) up to 3 times. If the contention persists it falls back to pessimistic locking to allow the transaction to commit.

If a `Transaction` raises an exception, the macro returns `YDB_TP_RESTART` to retry. If the issue persists beyond the retry limit, the transaction is aborted with `YDB_TP_ROLLBACK`. See `src/tests/transaction` for an example.

You can pass a single `string` parameter to `Transaction("ABC")`. Inside the body cast `param` to `cstring` to access it:
```nim
let rc = Transaction("4711B"):
  let nbr = $cast[cstring](param)
  let id = Increment ^IDS("customer")
  Set: ^Customer(id, "account", nbr) = "Data"
```

You may use both the API and the DSL inside the transaction body.

Also DSL is supported in Multi-Threaded environment (compile with '--threads:on').
In this case the required `tptoken` will be automatically set by the DSL macros.

Inside the multi-threaded transaction body you have access to:
- `tptoken`: uint64
- `errstr`: ptr struct_ydb_buffer_t
- `param`: pointer

Transactions commit automatically at the end of their scope. For an example of `Transaction` usage see `m/bidwars.nim`. 

You can pass data to the Transaction scope via the YottaDB's local variables:

```nim
Set: ctx("somedata") = "ABC"
proc doTransaction() =
    let rc = Transaction:
        Set: ^Data(4711) = Get ctx("somedata")
```
For background on YottaDB multi-threaded transactions read the YottaDB docs: https://docs.yottadb.com/MultiLangProgGuide/programmingnotes.html#threads-txn-proc

# Call-In Interface
There is a mechanism to call M-Code from Nim via DSL:
```nim
let result = CallM method2("Hello World")
assert result == "TheResultFrom YDB CTX=Hello World"
```
The `CallM` macro passes the parameter (Hello World) to the local variable `CTX` which can be then read out by the M-script:
```bash
method2 ; echo back some text with CTX (single argument)
        set RESULT="TheResultFrom YDB CTX="_CTX
        quit
```
Instead of a single argument string, a JSON object can also be passed to the CallM macro:
```nim
let data = parseJson("""{
    "total": {
        "RegT Margin": "896,255 USD",
        "current_initial": "468,562 USD",
    },
    "commodities": {
        "current_initial": "13,794 USD",
        "Prdctd Pst-xpry Mrgn @ Opn": "0 USD",
    }
  }""")
```
The `CTX` local will be build in the form:
```nim
CTX("commodities","PrdctdPst-xpryMrgnOpn")="0 USD"
CTX("commodities","current_initial")="13,794 USD"
CTX("total","RegTMargin")="896,255 USD"
CTX("total","current_initial")="468,562 USD"
```

`CallM` always exchanges strings through `CTX`/`RESULT`. 
For typed call-ins
(`ydb_int_t` … `ydb_double_t`, `ydb_char_t*`, `ydb_string_t*`,
`ydb_buffer_t*`, `I`/`O`/`IO`, return values) use `ciCallAnyC` / `ciCallC` and
the `ci*` constructors. See [callin_interface.md](callin_interface.md) and
`src/tests/callin_types.nim`.
