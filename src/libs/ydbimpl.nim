import std/[strutils, strformat]
import std/macros
import std/atomics
import ydbtypes
import libydb
import ydberror
import libs/parsers

# Constants for buffer sizes used throughout YottaDB API calls
const
  BUFFER_GLOBAL_SIZE = 256
  BUFFER_IDX_SIZE = 256
  INCRBUF_SIZE = 32
  EMPTY_STRING = ""
  YDB_ERR_TIMEOUT_MSG ="YDB_ERR_TPTIMEOUT raised by db engine"
  YDB_TP_RESTART_MSG = "YDB_TP_RESTART requested by db engine"
  YDB_TP_ROLLBACK_MSG = "YDB_TP_ROLLBACK requested by db engine"


# Thread-local buffers to avoid re-allocating buffers on every call and keep state per-thread.
var
  buf_initialized {.threadvar.}: bool
  ERRMSG {.threadvar.}: ydb_buffer_t
  DATABUF {.threadvar.}: ydb_buffer_t
  INCRBUF {.threadvar.}: ydb_buffer_t
  GLOBAL {.threadvar.}: ydb_buffer_t
  NAMES {.threadvar.}: array[0..YDB_MAX_NAMES-1, ydb_buffer_t] # for delete_excl
  # Padding entries of the variadic `ydb_lock` call: YottaDB reads only the
  # first `numlocks` triples, all remaining ones share these empty buffers
  # (they are never read, written or freed).
  lockPadName {.threadvar.}: ydb_buffer_t
  lockPadSubs {.threadvar.}: seq[ydb_buffer_t]

var stopRequested: Atomic[bool]


# Register buffer cleanup at process exit (atexit hook).
# Ensures allocated memory is released properly.
{.push header: "<stdlib.h>".}
proc atexit(f: proc() {.noconv.}) {.importc.}
{.pop.}


# -----------------------------------
# Buffer allocation and management
# -----------------------------------
template allocCString(s: string): cstring =
  ## Allocate a new NUL-terminated C-string from a Nim string.
  let buf = cast[ptr UncheckedArray[char]](alloc(s.len + 1))
  if s.len > 0:
    copyMem(addr(buf[0]), s[0].addr, s.len)
  buf[s.len] = '\0'
  cast[cstring](buf)

proc newBuffer(size: int): ydb_buffer_t =
  ## A zero filled buffer with `size` bytes of capacity and no data
  ## (`len_used = 0`), for use as an output buffer of the YottaDB API.
  ydb_buffer_t(len_alloc: size.uint32, len_used: 0,
               buf_addr: cast[cstring](alloc0(max(size, 1))))

proc deallocBuffer(buffer: ydb_buffer_t) =
  ## Free a single ydb_buffer_t if allocated  
  if buffer.buf_addr != nil:
    dealloc(buffer.buf_addr)

# Overloads to free collections of ydb_buffer_t
proc deallocBuffer(bufferArr: openArray[ydb_buffer_t]) =
  for i in 0..<len(bufferArr):
    deallocBuffer(bufferArr[i])

proc deallocBuffer(bufferSeq: seq[ydb_buffer_t]) =
  for buf in bufferSeq:
    deallocBuffer(buf)

# ------------
# YdbBuffer 
# ------------
proc stringToYdbBuffer(name: string): ydb_buffer_t =
  ## Create a new ydb_buffer_t initialized from a Nim string
  ydb_buffer_t(len_alloc: name.len.uint32, len_used: name.len.uint32, buf_addr: allocCString(name))

proc setYdbBuffer(buffer: var ydb_buffer_t, name: string) =
  ## Assign a string value to an existing ydb_buffer_t. If the value does not fit
  ## the buffer's capacity, the buffer is replaced by a larger one (so the common
  ## case stays allocation-free while long names/subscripts no longer overflow).
  if name.len <= int(buffer.len_alloc):
    buffer.len_used = name.len.uint32
    if buffer.len_used > 0:
      copyMem(addr(buffer.buf_addr[0]), name[0].addr, name.len)
  else:
    deallocBuffer(buffer)
    buffer = stringToYdbBuffer(name)
    
template setYdbBuffer(buffer: var openArray[ydb_buffer_t], names: openArray[string]) =
  ## Assign multiple string values to an array of ydb_buffer_t
  doAssert names.len <= buffer.len, "too many values for the buffer array"
  for idx in 0..<names.len:
    setYdbBuffer(buffer[idx], names[idx])


proc cleanupBuffers() {.noconv} =
  # Free all thread-local buffers at exit
  deallocBuffer(ERRMSG)
  deallocBuffer(DATABUF)
  deallocBuffer(INCRBUF)
  deallocBuffer(GLOBAL)
  deallocBuffer(NAMES)


proc handleCtrlC() {.noconv.} =
    stopRequested.store(true)


# ----------------------------------
# Buffer initialization & cleanup
# ----------------------------------
proc initBuffers() =
    ## Ensure buffers are allocated before first use.
    ERRMSG = newBuffer(YDB_MAX_ERRORMSG)
    DATABUF = newBuffer(YDB_MAX_BUF_SIZE)
    INCRBUF = newBuffer(INCRBUF_SIZE)
    GLOBAL = newBuffer(BUFFER_GLOBAL_SIZE)
    for idx in 0..<YDB_MAX_NAMES:
        NAMES[idx] = newBuffer(BUFFER_IDX_SIZE)

    # Register cleanup to run automatically at process exit
    atexit(cleanupBuffers)
    # Register Control-C hook
    setControlCHook(handleCtrlC)

    buf_initialized = true


template checkBuffers() =
    if not buf_initialized:
        initBuffers()

macro dbCall(fn: untyped; args: varargs[untyped]): untyped =
  ## Call the single threaded (`_s`) or multi threaded (`_st`) variant of a
  ## YottaDB API function and return its status code:
  ##
  ##   `dbCall(ydb_get, gbl, nsubs, idx, DATABUF.addr)`
  ##   -> `ydb_get_st(TPTOKEN, ERRMSG.addr, gbl, nsubs, idx, DATABUF.addr)`
  let suffix = if compileOption("threads"): "_st" else: "_s"
  result = newCall(ident(fn.strVal & suffix))
  if compileOption("threads"):
    result.add ident"TPTOKEN"
    result.add newTree(nnkAddr, ident"ERRMSG")
  for arg in args:
    result.add arg

# ----------------------------------------------------------
# YottaDB API Wrappers (safe Nim procs around C functions)
# ----------------------------------------------------------
proc ydbMessage*(status: int): string =
    ## Error message text for the status code `status` of a failed call.
    if stopRequested.load():
        return fmt"{status} : {getYdbError(status)}"

    if status == YDB_OK: return

    checkBuffers()
    let rc =
      when compileOption("threads"):
        ydb_message_t(TPTOKEN, ERRMSG.addr, status.cint, ERRMSG.addr)
      else:
        ydb_message(status.cint, ERRMSG.addr)

    if rc != YDB_OK:
        return fmt"{status} : {getYdbError(status)}"
    let n = ERRMSG.len_used.int
    var msg = newString(n)
    if n > 0: copyMem(addr msg[0], ERRMSG.buf_addr, n)
    fmt"{status}, {strip(msg)}"


template checkRC(status: int) =
  ## Raise the Nim exception matching a YottaDB status code.
  case status
  of YDB_OK, YDB_ERR_NODEEND, YDB_ERR_GVUNDEF:
    discard
  of YDB_TP_RESTART:
    raise newException(TpRestart, YDB_TP_RESTART_MSG)
  of YDB_ERR_TPTIMEOUT:
    raise newException(TpRestart, YDB_ERR_TIMEOUT_MSG)
  of YDB_TP_ROLLBACK:
    raise newException(TpRollback, YDB_TP_ROLLBACK_MSG)
  else:
    if status < YDB_OK:
      raise newException(YdbError, ydbMessage(status))


proc ydb_tp_start(myTxn: ydb_tpfnptr_t, param: string, transid:string): int =
  ## Start a single-threaded transaction
  checkBuffers()
  result = ydb_tp_s(myTxn, cast[pointer](param.cstring), transid.cstring, 0, GLOBAL.addr)
  if result < YDB_OK: checkRC(result)   # RESTART/ROLLBACK are results

proc ydb_tp_start(myTxn: ydb_tpfnptr_t, param: int, transid:string): int =
  ## Start a single-threaded transaction
  checkBuffers()
  result = ydb_tp_s(myTxn, cast[pointer](param.cint), transid.cstring, 0, GLOBAL.addr)
  if result < YDB_OK: checkRC(result)   # RESTART/ROLLBACK are results

proc ydb_tp_start(myTxn: ydb_tpfnptr_t, param: pointer, transid:string): int =
  ## Start a single-threaded transaction, passing `param` unchanged to the
  ## callback (e.g. a pointer to caller-owned data).
  checkBuffers()
  result = ydb_tp_s(myTxn, param, transid.cstring, 0, GLOBAL.addr)
  if result < YDB_OK: checkRC(result)   # RESTART/ROLLBACK are results

proc ydb_tp2_start(myTxn: YDB_tp2fnptr_t, param:string, transid:string): int =
  ## Start a multi-threaded transaction
  checkBuffers()
  result = ydb_tp_st(0.uint64, ERRMSG.addr, cast[ydb_tp2fnptr_t](myTxn), cast[pointer](param.cstring), transid.cstring, 0, GLOBAL.addr)
  if result < YDB_OK: checkRC(result)   # RESTART/ROLLBACK are results

proc ydb_tp2_start(myTxn: YDB_tp2fnptr_t, param:int, transid:string): int =
  ## Start a multi-threaded transaction
  checkBuffers()
  result = ydb_tp_st(0.uint64, ERRMSG.addr, cast[ydb_tp2fnptr_t](myTxn), cast[pointer](param.cint), transid.cstring, 0, GLOBAL.addr)
  if result < YDB_OK: checkRC(result)   # RESTART/ROLLBACK are results

proc ydb_tp2_start(myTxn: YDB_tp2fnptr_t, param:pointer, transid:string): int =
  ## Start a multi-threaded transaction, passing `param` unchanged to the
  ## callback (e.g. a pointer to caller-owned data).
  checkBuffers()
  result = ydb_tp_st(0.uint64, ERRMSG.addr, cast[ydb_tp2fnptr_t](myTxn), param, transid.cstring, 0, GLOBAL.addr)
  if result < YDB_OK: checkRC(result)   # RESTART/ROLLBACK are results

proc ydb_tp_mt*[T: YDB_tp2fnptr_t](myTxnProc: T, param: string = "", transid: string = ""): int =
  ydb_tp2_start(myTxnProc, param, transid)

proc ydb_tp_mt*[T: YDB_tp2fnptr_t](myTxnProc: T, param: int, transid: string = ""): int =
  ydb_tp2_start(myTxnProc, param, transid)

proc ydb_tp_mt*[T: YDB_tp2fnptr_t](myTxnProc: T, param: pointer, transid: string = ""): int =
  ydb_tp2_start(myTxnProc, param, transid)

proc ydb_tp*(myTxnProc: ydb_tpfnptr_t, param: string = "", transid: string = ""): int =
  ydb_tp_start(myTxnProc, param, transid)

proc ydb_tp*(myTxnProc: ydb_tpfnptr_t, param: int, transid: string = ""): int =
  ydb_tp_start(myTxnProc, param, transid)

proc ydb_tp*(myTxnProc: ydb_tpfnptr_t, param: pointer, transid: string = ""): int =
  ydb_tp_start(myTxnProc, param, transid)


proc ydb_delete_excl*(names: seq[string] = @[]) =
  ## Delete all locals except the specified names
  if names.len > YDB_MAX_NAMES:
    raise newException(YdbError,
      fmt"Too many names. Only {YDB_MAX_NAMES} are allowed")
  checkBuffers()
  setYdbBuffer(NAMES, names)
  let rc = dbCall(ydb_delete_excl, names.len.cint, NAMES[0].addr)
  checkRC(rc)


# --- Locks ---
macro lockCall(names, subslen, subs, numLocks, timeout: untyped): untyped =
  ## Emit the variadic `ydb_lock_s`/`ydb_lock_st` call with all `YDB_MAX_NAMES`
  ## argument triples. YottaDB reads only the first `numLocks` of them; the
  ## padding entries point at a shared empty buffer.
  let suffix = if compileOption("threads"): "_st" else: "_s"
  result = newCall(ident("ydb_lock" & suffix))
  if compileOption("threads"):
    result.add ident"TPTOKEN"
    result.add newTree(nnkAddr, ident"ERRMSG")
  result.add timeout
  result.add newTree(nnkDotExpr, numLocks, ident"cint")
  for i in 0 ..< YDB_MAX_NAMES:
    result.add newTree(nnkAddr, newTree(nnkBracketExpr, names, newLit i))
    result.add newTree(nnkBracketExpr, subslen, newLit i)
    result.add newTree(nnkAddr,
      newTree(nnkBracketExpr, newTree(nnkBracketExpr, subs, newLit i), newLit 0))

proc ydb_lock*(timeout_nsec: int, keys: seq[Subscripts]) =
  ## Acquire Lock on a node(s) with timeout in nsec
  if keys.len > YDB_MAX_NAMES:
    raise newException(YdbError,
      fmt"Too many arguments. Only {YDB_MAX_NAMES} are allowed")
  checkBuffers()

  var names: array[YDB_MAX_NAMES, ydb_buffer_t]
  var subs: array[YDB_MAX_NAMES, seq[ydb_buffer_t]]
  var subslen: array[YDB_MAX_NAMES, cint]
  defer:                       # only the real entries are ours to free
    for i in 0 ..< keys.len:
      deallocBuffer(names[i])
      deallocBuffer(subs[i])

  for i, specs in keys:
    names[i] = stringToYdbBuffer(specs[0])
    subs[i] = newSeqOfCap[ydb_buffer_t](specs.len)
    for j in 1 ..< specs.len:
      subs[i].add stringToYdbBuffer(specs[j])
    if subs[i].len == 0:
      subs[i].add ydb_buffer_t()  # `addr subs[i][0]` must be valid
    subslen[i] =
      # `Lock: ^GBL` arrives as one empty subscript: the variable itself
      if subs[i].len == 1 and subs[i][0].len_used == 0: 0
      else: subs[i].len.cint

  # YottaDB reads only `keys.len` triples, but every argument of the variadic
  # call has to be a valid address: all remaining triples share an empty buffer.
  if lockPadSubs.len == 0: lockPadSubs.add ydb_buffer_t()
  for i in keys.len ..< YDB_MAX_NAMES:
    names[i] = lockPadName
    subs[i] = lockPadSubs
    subslen[i] = 0

  let rc = lockCall(names, subslen, subs, keys.len, cast[culonglong](timeout_nsec))
  if rc < YDB_OK:
    raise newException(YdbError, fmt"{ydbMessage(rc)}, {keys})")
  elif rc == YDB_LOCK_TIMEOUT:
    raise newException(YdbError, fmt"YDB_LOCK_TIMEOUT while setting: {keys}")



# ----------- Call In Interface -------------

proc ydb_ci*(name: string) =
  ## Call into a M routine (CI = call-in) with NO arguments, and NO return argument
  ## Pass variables via local or global variables back and forth
  checkBuffers()
  let rc =
    when compileOption("threads"):
      ydb_ci_t(TPTOKEN, ERRMSG.addr, name.cstring)   # there is no `ydb_ci_s`
    else:
      ydb_ci(name.cstring)
  checkRC(rc)


proc str2zwr*(name: string): string =
  ## Convert binary string: "hello\9World" -> "hello"_$C(9)_"World"
  checkBuffers()
  setYdbBuffer(DATABUF, name)
  var zwrbuf = newBuffer(max((name.len.float * 2.5).int, 16))
  defer: deallocBuffer(zwrbuf)

  var rc: int
  while true:
    rc = dbCall(ydb_str2zwr, DATABUF.addr, zwrbuf.addr)
    if rc != YDB_ERR_INVSTRLEN: break
    # `len_used` is the buffer size YottaDB needs: grow and retry.
    let need = max(zwrbuf.len_used.int, zwrbuf.len_alloc.int * 2)
    deallocBuffer(zwrbuf)
    zwrbuf = newBuffer(need)
  checkRC(rc)

  let n = zwrbuf.len_used.int
  result = newString(n)
  if n > 0: copyMem(addr result[0], zwrbuf.buf_addr, n)


proc zwr2str*(name: string): string =
  ## Convert converted binary string: "hello"_$C(9)_"World" -> "hello\9World"
  checkBuffers()
  setYdbBuffer(DATABUF, name)
  let rc = dbCall(ydb_zwr2str, DATABUF.addr, DATABUF.addr)
  checkRC(rc)

  let n = DATABUF.len_used.int
  result = newString(n)
  if n > 0: copyMem(addr result[0], DATABUF.buf_addr, n)


# ----------------------------------------------------------
# YdbKey API (allocation-free variant)
# ----------------------------------------------------------
# A `YdbKey` owns its name and subscript buffers, so these overloads do not
# allocate for the keys themselves. `ydb_node_next` and `ydb_subscript_next`
# write their results directly into the key / a caller-provided string.

const
  BLOB_PREFIX = "___$0"     # start of a large-value block marker
  BLOB_MARKER_LEN = 16      # "___$" & 8 digits & "$___"

proc fetchValue(k: var YdbKey): cint =
  ## Fetch the value of the key's node into DATABUF.
  var gbl = k.nameBuffer()
  let idx = k.subBuffers()
  DATABUF.len_used = 0
  dbCall(ydb_get, gbl.addr, k.nsubs.cint, idx[0].addr, DATABUF.addr)

proc setBlockMarker(k: var YdbKey, i: int, blockNo: int) =
  ## Write the block marker `___$nnnnnnnn$___` as subscript `i`.
  var buf: array[BLOB_MARKER_LEN, char]
  buf[0] = '_'; buf[1] = '_'; buf[2] = '_'; buf[3] = '$'
  buf[12] = '$'; buf[13] = '_'; buf[14] = '_'; buf[15] = '_'
  var v = blockNo
  for p in 0..<8:
    buf[11 - p] = char(ord('0') + (v mod 10))
    v = v div 10
  k.setSub(i, buf)

proc ydb_data*(k: var YdbKey): int =
  ## Check existence/type of the key's node.
  ## Return codes: 0 = no data, 1 = data, 10 = child nodes, 11 = both.
  checkBuffers()
  var gbl = k.nameBuffer()
  let idx = k.subBuffers()
  var value: cuint = 0

  let rc = dbCall(ydb_data, gbl.addr, k.nsubs.cint, idx[0].addr, value.addr)
  checkRC(rc)
  return value.int

proc ydb_delete*(k: var YdbKey, deltype: uint) =
  ## Delete the node or subtree identified by the key.
  checkBuffers()
  var gbl = k.nameBuffer()
  let idx = k.subBuffers()

  let rc = dbCall(ydb_delete, gbl.addr, k.nsubs.cint, idx[0].addr, cast[cint](deltype))
  checkRC(rc)

proc subscriptTraverse(k: var YdbKey, previous: bool, dst: var string): int =
  ## Next/previous subscript at the level of the key's last subscript.
  ## Writes the result into `dst` (its capacity is reused).
  checkBuffers()
  let savedN = k.nsubs
  if savedN == 0:
    k.setSub(0, EMPTY_STRING)   # special case: first/last subscript at this level

  var gbl = k.nameBuffer()
  let idx = k.subBuffers()
  DATABUF.len_used = 0

  let rc =
    if previous:
      dbCall(ydb_subscript_previous, gbl.addr, k.nsubs.cint, idx[0].addr, DATABUF.addr)
    else:
      dbCall(ydb_subscript_next, gbl.addr, k.nsubs.cint, idx[0].addr, DATABUF.addr)

  k.setSubsLen(savedN)
  result = rc

  if rc == YDB_OK:
    let n = DATABUF.len_used.int
    dst.setLen(n)
    if n > 0:
      copyMem(addr dst[0], DATABUF.buf_addr[0].addr, n)
    # Move the cursor: the key now points at the returned subscript, so the
    # next call continues after it (like ydb_node_next).
    if savedN == 0:
      k.setSub(0, dst)
    else:
      k.setSub(savedN - 1, dst)
  elif rc == YDB_ERR_NODEEND:
    dst.setLen(0)
  else:
    checkRC(rc)

proc ydb_subscript_next*(k: var YdbKey, dst: var string): int =
  ## Write the next subscript at the current level into `dst` and move `k` to
  ## that subscript. Repeated calls therefore traverse all subscripts of the
  ## level:
  ##
  ## .. code-block:: nim
  ##   var k = initYdbKey("^orders")
  ##   var sub = ""
  ##   while ydb_subscript_next(k, sub) == YDB_OK:
  ##     echo sub
  ##
  ## Returns `YDB_OK` or `YDB_ERR_NODEEND`; raises on real errors.
  subscriptTraverse(k, false, dst)

proc ydb_subscript_previous*(k: var YdbKey, dst: var string): int =
  ## Write the previous subscript at the current level into `dst` and move `k`
  ## to that subscript.
  ## Returns `YDB_OK` or `YDB_ERR_NODEEND`; raises on real errors.
  subscriptTraverse(k, true, dst)

proc ydb_subscript_next*(k: var YdbKey): string =
  ## Convenience variant of `ydb_subscript_next` that returns the subscript.
  discard subscriptTraverse(k, false, result)

proc ydb_subscript_previous*(k: var YdbKey): string =
  ## Convenience variant of `ydb_subscript_previous` that returns the subscript.
  discard subscriptTraverse(k, true, result)

proc nodeTraverse(k: var YdbKey, previous: bool): int =
  ## Advance the key in place to the next/previous node of the tree.
  checkBuffers()
  # Traversal writes the result into the key's subscript buffers, so a
  # zero-copy `setKeyView` key (pointing into caller memory) must not be used.
  doAssert not k.isView, "ydb_node_next/previous need an owned YdbKey (initYdbKey)"
  let savedN = k.nsubs

  # YottaDB rejects NULL buf_addr entries in ret_subsarray.
  for i in 0..<YDB_MAX_SUBS:
    if k.cbufs[i].buf_addr == nil:
      k.reserveSub(i, YDB_KEY_INITIAL_CAP)
  if previous and savedN == 0:
    k.setMaxSubscripts()

  var gbl = k.nameBuffer()
  let idx = k.subBuffers()
  var retUsed: cint = YDB_MAX_SUBS
  var rc: int

  while true:
    retUsed = YDB_MAX_SUBS

    rc =
      if previous:
        dbCall(ydb_node_previous, gbl.addr, k.nsubs.cint, idx[0].addr, retUsed.addr, idx[0].addr)
      else:
        dbCall(ydb_node_next, gbl.addr, k.nsubs.cint, idx[0].addr, retUsed.addr, idx[0].addr)

    if rc == YDB_ERR_INVSTRLEN:
      # retUsed is the index of the subscript buffer that was too small and
      # its len_used holds the required size. Grow and retry.
      let i = retUsed.int
      if i < 0 or i >= YDB_MAX_SUBS or idx[i].len_used.int <= k.subs[i].len:
        raise newException(YdbError,
          "cannot grow the subscript buffer for ydb_node_next/previous")
      k.reserveSub(i, idx[i].len_used.int)
      continue
    break

  result = rc
  if rc == YDB_OK and retUsed.int == 0:
    # YottaDB returned the unsubscripted variable itself (a node with a value
    # but no subscripts). Treat it as the end of the tree, like the former
    # Subscripts based API did. Without this a reverse walk would position the
    # key at 0 subscripts and the next call would wrap around to the last node
    # forever.
    k.setSubsLen(savedN)
    result = YDB_ERR_NODEEND
  elif rc == YDB_OK:
    k.nsubs = retUsed.int
    for i in 0..<k.nsubs:
      k.subUsed[i] = idx[i].len_used.int
    for i in k.nsubs ..< YDB_MAX_SUBS:
      idx[i].len_used = 0
  else:
    k.setSubsLen(savedN)

proc ydb_node_next*(k: var YdbKey): int =
  ## Advance `k` in place to the next node of its tree.
  ## Returns `YDB_OK` or `YDB_ERR_NODEEND`; raises on real errors.
  ## The key is unchanged when the end of the tree is reached.
  nodeTraverse(k, false)

proc ydb_node_previous*(k: var YdbKey): int =
  ## Move `k` in place to the previous node of its tree. With no subscripts,
  ## the key is positioned at the last node of the tree.
  ## Returns `YDB_OK` or `YDB_ERR_NODEEND`; raises on real errors.
  nodeTraverse(k, true)

proc getBlob(k: var YdbKey): string =
  ## Reassemble a value that `ydb_set` split into 1 MiB blocks.
  let savedN = k.nsubs
  defer: k.setSubsLen(savedN)

  k.addSub(EMPTY_STRING)
  k.setBlockMarker(k.nsubs - 1, 0)
  var nextSub = ""

  while true:
    let rc = fetchValue(k)
    if rc != YDB_OK:
      if rc == YDB_ERR_GVUNDEF: break
      checkRC(rc)

    let n = DATABUF.len_used.int
    if n > 0:
      let oldLen = result.len
      result.setLen(oldLen + n)
      copyMem(addr result[oldLen], DATABUF.buf_addr[0].addr, n)

    discard ydb_subscript_next(k, nextSub)
    if not nextSub.startsWith(BLOB_PREFIX): break
    k.setSub(k.nsubs - 1, nextSub)

proc ydb_get*(k: var YdbKey): string =
  ## Retrieve the value of the key's node. Returns an empty string if the node
  ## does not exist or has no value.
  ##
  ## A special variable (`$JOB`, `$TRESTART`, ...) that yields no value raises
  ## `YdbError`, because reading such a variable is an error rather than a
  ## missing node.
  checkBuffers()
  let rc = fetchValue(k)
  if rc == YDB_OK:
    if DATABUF.len_used > 0:
      let n = DATABUF.len_used.int
      result.setLen(n)
      copyMem(addr result[0], DATABUF.buf_addr[0].addr, n)
    elif k.nameUsed > 0 and k.nameBuf.buf_addr != nil and k.nameBuf.buf_addr[0] == '$':
      raise newException(YdbError, "Cannot access special var: " & k.globalName)
  elif rc == YDB_ERR_GVUNDEF:
    # A node without a value may still hold a large value split into blocks.
    result = getBlob(k)
  else:
    checkRC(rc)

proc ydb_set*(k: var YdbKey, value: string) =
  ## Set the value of the key's node.
  checkBuffers()
  var gbl = k.nameBuffer()
  let idx = k.subBuffers()

  if value.len <= YDB_MAX_BUF_SIZE:
    # YottaDB only reads the value, so point directly into `value`
    var vbuf = ydb_buffer_t(
      len_alloc: value.len.uint32,
      len_used: value.len.uint32,
      buf_addr: (if value.len == 0: nil else: cast[cstring](unsafeAddr value[0])))
    let rc = dbCall(ydb_set, gbl.addr, k.nsubs.cint, idx[0].addr, vbuf.addr)
    checkRC(rc)
  else:
    # Remove the old node/tree, then write 1 MiB blocks as child subscripts.
    ydb_delete(k, YDB_DEL_TREE)

    let savedN = k.nsubs
    defer: k.setSubsLen(savedN)
    k.addSub(EMPTY_STRING)

    var offset = 0
    var blockNo = 0
    while offset < value.len:
      let n = min(YDB_MAX_BUF_SIZE, value.len - offset)
      k.setBlockMarker(k.nsubs - 1, blockNo)
      var vbuf = ydb_buffer_t(
        len_alloc: n.uint32,
        len_used: n.uint32,
        buf_addr: cast[cstring](unsafeAddr value[offset]))
      let rc = dbCall(ydb_set, gbl.addr, k.nsubs.cint, idx[0].addr, vbuf.addr)
      checkRC(rc)
      inc offset, n
      inc blockNo

proc ydb_increment*(k: var YdbKey, value: int = 1): int =
  ## Atomically increment the key's node and return the new value.
  checkBuffers()
  var gbl = k.nameBuffer()
  let idx = k.subBuffers()

  var ibuf: array[24, char]
  let start = formatInt(ibuf, value)
  var incbuf = ydb_buffer_t(
    len_alloc: uint32(ibuf.len - start),
    len_used: uint32(ibuf.len - start),
    buf_addr: cast[cstring](addr ibuf[start]))

  INCRBUF.len_used = 0
  let rc = dbCall(ydb_incr, gbl.addr, k.nsubs.cint, idx[0].addr, incbuf.addr, INCRBUF.addr)
  checkRC(rc)

  try:
    result = parseFastInt(cast[ptr UncheckedArray[char]](INCRBUF.buf_addr), INCRBUF.len_used.int)
  except:
    raise newException(YdbError, "Illegal Number. Tried to parse increment result")

proc ydb_lock_incr*(timeout_nsec: int, k: var YdbKey) =
  ## Increment the lock for the key's node.
  checkBuffers()
  var gbl = k.nameBuffer()
  let idx = k.subBuffers()

  let rc = dbCall(ydb_lock_incr, timeout_nsec.culonglong, gbl.addr, k.nsubs.cint, idx[0].addr)
  if rc == YDB_LOCK_TIMEOUT:
    raise newException(YdbError, "YDB_LOCK_TIMEOUT while setting: " & $k)
  else:
    checkRC(rc)

proc ydb_lock_decr*(k: var YdbKey) =
  ## Decrement the lock for the key's node.
  checkBuffers()
  var gbl = k.nameBuffer()
  let idx = k.subBuffers()

  let rc = dbCall(ydb_lock_decr, gbl.addr, k.nsubs.cint, idx[0].addr)
  checkRC(rc)
