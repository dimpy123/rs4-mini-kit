import pickle,datetime,collections,struct
def frames(stream):
    i=0; s=bytes(stream)
    while i<len(s):
        if s[i]!=0x55: i+=1; continue
        if i+3>len(s): break
        L=s[i+1]|((s[i+2]&3)<<8)
        if L<13 or i+L>len(s): 
            if i+L>len(s): break
            i+=1; continue
        f=s[i:i+L]; yield i,f; i+=L
def parse(f):
    return dict(src=f[4],dst=f[5],seq=struct.unpack('<H',f[6:8])[0],typ=f[8],set=f[9],id=f[10],pl=f[11:-2])
