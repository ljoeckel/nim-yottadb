const libYdb* {.strdefine.} = "libyottadb.so"   # or -d:libYdb=/abs/path/libyottadb.so
{.push dynlib: libYdb, cdecl.}

const
  YDB_DEL_TREE* = cuint(1)
  YDB_DEL_NODE* = cuint(2)

  # Call-In limits from gparam_list.h / libyottadb.h
  MAX_ACTUALS* = 32               # maximum parameters passed to/from M
  PUSH_PARM_OVERHEAD* = 4
  MAX_GPARAM_LIST_ARGS* = MAX_ACTUALS + PUSH_PARM_OVERHEAD
  YDB_MAX_PARMS* = 32             # maximum parameters for a call-in


type
  struct_ydb_buffer_t* {.pure, inheritable, bycopy.} = object
    len_alloc*: cuint
    len_used*: cuint
    buf_addr*: cstring
  ydb_buffer_t* = struct_ydb_buffer_t

  # C types used by the Call-In interface (libyottadb.h)
  ydb_status_t* = cint
  ydb_int_t* = cint
  ydb_uint_t* = cuint
  ydb_long_t* = clong
  ydb_ulong_t* = culong
  ydb_int64_t* = int64
  ydb_uint64_t* = uint64
  ydb_float_t* = cfloat
  ydb_double_t* = cdouble
  ydb_char_t* = char

  struct_ydb_string_t* {.pure, inheritable, bycopy.} = object
    length*: culong             # bytes used (I/IO) or preallocated size (O)
    address*: cstring
  ydb_string_t* = struct_ydb_string_t

  struct_ci_name_descriptor* {.pure, inheritable, bycopy.} = object
    rtn_name*: ydb_string_t
    handle*: pointer            # YottaDB private; must be nil on first use
  ci_name_descriptor* = struct_ci_name_descriptor

  struct_ci_parm_type* {.pure, inheritable, bycopy.} = object
    input_mask*: cuint          # bit 0 = parameter 1, ...
    output_mask*: cuint
  ci_parm_type* = struct_ci_parm_type

  # Layout of gparam_list.h: an intptr_t count followed by the argument words.
  # Used by ydb_call_variadic_plist_func() to call a variadic C function.
  struct_gparam_list* {.pure, inheritable, bycopy.} = object
    n*: int
    arg*: array[MAX_GPARAM_LIST_ARGS, pointer]
  gparam_list* = struct_gparam_list

  ydb_vplist_func* = proc(): uint {.cdecl.}   # uintptr_t (*)(void)

  ydb_tpfnptr_t* = proc (a0: pointer): cint {.cdecl.}
  ydb_tp2fnptr_t* = proc (a0: uint64; a1: ptr ydb_buffer_t; a2: pointer): cint {.cdecl.}


proc ydb_exit*(): cint {.cdecl, importc: "ydb_exit".}

proc ydb_message*(status: cint; msg_buff: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_message".}

proc ydb_message_t*(tptoken: uint64; errstr: ptr ydb_buffer_t; status: cint; msg_buff: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_message_t".}

proc ydb_ci*(c_rtn_name: cstring): cint {.cdecl, varargs, importc: "ydb_ci".}

proc ydb_ci_t*(tptoken: uint64; errstr: ptr ydb_buffer_t; c_rtn_name: cstring): cint {.cdecl, varargs, importc: "ydb_ci_t".}

# Direct variadic aliases (unique Nim names) used by the macro-generated
# Call-In calls in libs/ydbci. The C symbol is the same as ydb_ci/ydb_ci_t.
proc ydb_ci_v*(c_rtn_name: cstring): cint {.cdecl, varargs, importc: "ydb_ci".}

proc ydb_ci_t_v*(tptoken: uint64; errstr: ptr ydb_buffer_t; c_rtn_name: cstring): cint {.cdecl, varargs, importc: "ydb_ci_t".}

proc ydb_cip_v*(ci_info: pointer): cint {.cdecl, varargs, importc: "ydb_cip".}

proc ydb_cip_t_v*(tptoken: uint64; errstr: ptr ydb_buffer_t; ci_info: pointer): cint {.cdecl, varargs, importc: "ydb_cip_t".}

# --- Call-In support: portable invocation of the variadic ydb_ci* functions ---
# Language wrappers must not rely on their own C varargs support (promotions,
# 32-bit splitting, ARM register alignment). YottaDB exports this helper that
# drives a variadic function from a gparam_list.
proc ydb_call_variadic_plist_func*(cgfunc: ydb_vplist_func; cvplist: ptr gparam_list): cint {.cdecl, importc: "ydb_call_variadic_plist_func".}

proc ydb_cip*(ci_info: ptr ci_name_descriptor): cint {.cdecl, varargs, importc: "ydb_cip".}

proc ydb_cip_t*(tptoken: uint64; errstr: ptr ydb_buffer_t; ci_info: ptr ci_name_descriptor): cint {.cdecl, varargs, importc: "ydb_cip_t".}

proc ydb_ci_tab_open*(fname: cstring; ret_value: ptr uint): cint {.cdecl, importc: "ydb_ci_tab_open".}

proc ydb_ci_tab_open_t*(tptoken: uint64; errstr: ptr ydb_buffer_t; fname: cstring; ret_value: ptr uint): cint {.cdecl, importc: "ydb_ci_tab_open_t".}

proc ydb_ci_tab_switch*(new_handle: uint; ret_old_handle: ptr uint): cint {.cdecl, importc: "ydb_ci_tab_switch".}

proc ydb_ci_tab_switch_t*(tptoken: uint64; errstr: ptr ydb_buffer_t; new_handle: uint; ret_old_handle: ptr uint): cint {.cdecl, importc: "ydb_ci_tab_switch_t".}

proc ydb_ci_get_info*(rtnname: cstring; pptype: ptr ci_parm_type): cint {.cdecl, importc: "ydb_ci_get_info".}

proc ydb_ci_get_info_t*(tptoken: uint64; errstr: ptr ydb_buffer_t; rtnname: cstring; pptype: ptr ci_parm_type): cint {.cdecl, importc: "ydb_ci_get_info_t".}

proc ydb_zstatus*(msg_buffer: cstring; buf_len: cint): cint {.cdecl, importc: "ydb_zstatus".}

proc ydb_data_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                 subsarray: ptr ydb_buffer_t; ret_value: ptr cuint): cint {.cdecl, importc: "ydb_data_s".}

proc ydb_delete_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                   subsarray: ptr ydb_buffer_t; deltype: cint): cint {.cdecl, importc: "ydb_delete_s".}

proc ydb_delete_excl_s*(namecount: cint; varnames: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_delete_excl_s".}

proc ydb_get_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                subsarray: ptr ydb_buffer_t; ret_value: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_get_s".}

proc ydb_incr_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                 subsarray: ptr ydb_buffer_t; Increment: ptr ydb_buffer_t;
                 ret_value: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_incr_s".}

proc ydb_lock_s*(timeout_nsec: culonglong; namecount: cint): cint {.cdecl, varargs, importc: "ydb_lock_s".}

proc ydb_lock_decr_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                      subsarray: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_lock_decr_s".}

proc ydb_lock_incr_s*(timeout_nsec: culonglong; varname: ptr ydb_buffer_t;
                      subs_used: cint; subsarray: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_lock_incr_s".}

proc ydb_node_next_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                      subsarray: ptr ydb_buffer_t; ret_subs_used: ptr cint;
                      ret_subsarray: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_node_next_s".}

proc ydb_node_previous_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                          subsarray: ptr ydb_buffer_t; ret_subs_used: ptr cint;
                          ret_subsarray: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_node_previous_s".}

proc ydb_set_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                subsarray: ptr ydb_buffer_t; value: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_set_s".}

proc ydb_subscript_next_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                           subsarray: ptr ydb_buffer_t;
                           ret_value: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_subscript_next_s".}

proc ydb_subscript_previous_s*(varname: ptr ydb_buffer_t; subs_used: cint;
                               subsarray: ptr ydb_buffer_t;
                               ret_value: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_subscript_previous_s".}

proc ydb_tp_s*(tpfn: ydb_tpfnptr_t; tpfnparm: pointer; transid: cstring;
               namecount: cint; varnames: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_tp_s".}



proc ydb_data_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                  varname: ptr ydb_buffer_t; subs_used: cint;
                  subsarray: ptr ydb_buffer_t; ret_value: ptr cuint): cint {.cdecl, importc: "ydb_data_st".}

proc ydb_delete_excl_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                         namecount: cint; varnames: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_delete_excl_st".}

proc ydb_delete_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                    varname: ptr ydb_buffer_t; subs_used: cint;
                    subsarray: ptr ydb_buffer_t; deltype: cint): cint {.cdecl, importc: "ydb_delete_st".}

proc ydb_get_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                 varname: ptr ydb_buffer_t; subs_used: cint;
                 subsarray: ptr ydb_buffer_t; ret_value: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_get_st".}

proc ydb_incr_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                  varname: ptr ydb_buffer_t; subs_used: cint;
                  subsarray: ptr ydb_buffer_t; Increment: ptr ydb_buffer_t;
                  ret_value: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_incr_st".}

proc ydb_lock_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                  timeout_nsec: culonglong; namecount: cint): cint {.cdecl, varargs, importc: "ydb_lock_st".}

proc ydb_lock_decr_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                       varname: ptr ydb_buffer_t; subs_used: cint;
                       subsarray: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_lock_decr_st".}

proc ydb_lock_incr_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                       timeout_nsec: culonglong; varname: ptr ydb_buffer_t;
                       subs_used: cint; subsarray: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_lock_incr_st".}

proc ydb_node_next_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                       varname: ptr ydb_buffer_t; subs_used: cint;
                       subsarray: ptr ydb_buffer_t; ret_subs_used: ptr cint;
                       ret_subsarray: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_node_next_st".}

proc ydb_node_previous_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                           varname: ptr ydb_buffer_t; subs_used: cint;
                           subsarray: ptr ydb_buffer_t; ret_subs_used: ptr cint;
                           ret_subsarray: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_node_previous_st".}

proc ydb_set_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                 varname: ptr ydb_buffer_t; subs_used: cint;
                 subsarray: ptr ydb_buffer_t; value: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_set_st".}

proc ydb_subscript_next_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                            varname: ptr ydb_buffer_t; subs_used: cint;
                            subsarray: ptr ydb_buffer_t;
                            ret_value: ptr ydb_buffer_t): cint {.cdecl,importc: "ydb_subscript_next_st".}

proc ydb_subscript_previous_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                                varname: ptr ydb_buffer_t; subs_used: cint;
                                subsarray: ptr ydb_buffer_t;
                                ret_value: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_subscript_previous_st".}

proc ydb_tp_st*(tptoken: uint64; errstr: ptr ydb_buffer_t; tpfn: ydb_tp2fnptr_t;
                tpfnparm: pointer; transid: cstring; namecount: cint;
                varnames: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_tp_st".}

proc ydb_str2zwr_s*(str: ptr ydb_buffer_t; zwr: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_str2zwr_s".}

proc ydb_str2zwr_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                     str: ptr ydb_buffer_t; zwr: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_str2zwr_st".}

proc ydb_zwr2str_s*(zwr: ptr ydb_buffer_t; str: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_zwr2str_s".}

proc ydb_zwr2str_st*(tptoken: uint64; errstr: ptr ydb_buffer_t;
                     zwr: ptr ydb_buffer_t; str: ptr ydb_buffer_t): cint {.cdecl, importc: "ydb_zwr2str_st".}                     


{.pop.}