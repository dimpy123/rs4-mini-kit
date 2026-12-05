import sys, os; sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import struct,datetime,collections
from pklg import records
P=sys.argv[1]; HANDLES={0x47,0x55,0x5f}
def lt(t): return datetime.datetime.utcfromtimestamp(t).strftime('%H:%M:%S.%f')[:-3]
ops={0x52:'WRITE_CMD',0x12:'WRITE_REQ',0x1b:'NOTIFY',0x1d:'INDICATE',0x0a:'READ',0x0b:'READ_RSP',0x08:'READ_TYPE',0x09:'RT_RSP',0x10:'READ_GRP',0x11:'RG_RSP',0x04:'FIND_INFO',0x05:'FI_RSP',0x13:'WRITE_RSP',0x02:'MTU',0x03:'MTU_RSP'}
out=[]; buf={}
for t,typ,pl in records(P):
    if typ not in (2,3) or len(pl)<4: continue
    hf=struct.unpack('<H',pl[0:2])[0]; h=hf&0xfff; pb=(hf>>12)&3
    if h not in HANDLES: continue
    data=pl[4:]
    if pb==1:  # continuation
        if (h,typ) in buf: buf[(h,typ)][1]+=data
        else: continue
    else:
        buf[(h,typ)]=[t,bytearray(data)]
    t0,d=buf[(h,typ)]
    if len(d)<4: continue
    l2len,cid=struct.unpack('<HH',d[0:4])
    if len(d)-4<l2len: continue
    del buf[(h,typ)]
    if cid!=4: continue
    att=bytes(d[4:4+l2len])
    op=att[0]
    if op in (0x52,0x12,0x1b,0x1d,0x0b):
        ah=struct.unpack('<H',att[1:3])[0] if op!=0x0b else None
        out.append((t0,'PHONE>' if typ==2 else '<GIMBAL',ops[op],ah,att[3:] if op!=0x0b else att[1:]))
    else:
        out.append((t0,'PHONE>' if typ==2 else '<GIMBAL',ops.get(op,hex(op)),None,att[1:]))
import pickle; pickle.dump(out,open(sys.argv[2],'wb'))
c=collections.Counter((d,o,a) for _,d,o,a,_ in out)
for k,v in c.most_common(30): print(v,k)
