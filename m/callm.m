callm   ;
        quit

xzshow	;
	ZSHOW "G":RESULT
	;ZSHOW "G":^DBSTATS
	quit

method1 ; Echo back CTX set by Nim program
	; Use this form if 'Nim macro CallM' is used
  	set key="CTX"
	set i=0
	set RESULT="Traverse RESULT with QueryItr"
  	for  set key=$query(@key) quit:key=""  do
  	. set value=$get(@key)
	. set RESULT(i)=value
	. set i=i+1
        quit

method2 ; echo back some text with CTX (single argument)
        set RESULT="TheResultFrom YDB CTX="_CTX
        quit

method3 ; echo back some text with CTX (multiple arguments)
        set RESULT="From callin: CTX(1..4)="_CTX(1)_","_CTX(2)_","_CTX(3)_","_CTX(4)
	quit

; ---------------------------------------------------------------------
; Typed Call-In fixtures used by src/tests/callin_types.nim
; ---------------------------------------------------------------------

ciEcho(pstr,pnum,pdbl,pout,pio)
        set pout=$get(pstr)_"|"_pnum_"|"_pdbl
        set pio=pio+1
        quit

ciReturnInt(a,b)
        quit a+b

ciReturnStr(pstr)
        quit "Hello "_$get(pstr)

ciReturnBuf(pstr)
        quit $get(pstr)_"!"

ciReturnChars(pstr)
        quit "chars:"_$get(pstr)

ciBinaryLen(pstr,pn)
        set pn=$length(pstr)
        quit

ciOutTypes(pi,pu,pl,pul,pi64,pu64,pf,pd,pbuf)
        set pi=-123
        set pu=42
        set pl=-123456789012345678
        set pul=123456789012345678
        set pi64=-123456789012345678
        set pu64=123456789012345678
        set pf=1.5
        set pd=3.141592653589793
        set pbuf="outbuffer"
        quit

ciInNums(pi,pu,pl,pul,pi64,pu64,pout)
        set pout=pi_","_pu_","_pl_","_pul_","_pi64_","_pu64
        quit

ciFloatArgs(pf,pd,pfo,pdo)
        set pfo=pf*2
        set pdo=pd*2
        quit

ciOutStr(pin,pout)
        set pout=$get(pin)_"-out"
        quit
