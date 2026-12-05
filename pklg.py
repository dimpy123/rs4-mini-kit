import struct, sys, datetime, collections
def records(path):
    b=open(path,'rb').read(); i=0
    # detect endianness of length field
    le = struct.unpack('<I',b[0:4])[0] < 0x10000
    while i+13<=len(b):
        L = struct.unpack('<I' if le else '>I', b[i:i+4])[0]
        if L<9 or i+4+L>len(b): break
        ts = b[i+4:i+12]; typ=b[i+12]; pl=b[i+13:i+4+L]
        if le:
            sec,usec=struct.unpack('<II',ts)
        else:
            sec,usec=struct.unpack('>II',ts)
        yield sec+usec/1e6, typ, pl
        i += 4+L
if __name__=='__main__':
    c=collections.Counter(); first=last=None
    for t,typ,pl in records(sys.argv[1]):
        c[typ]+=1; first=first or t; last=t
    print(c)
    print(datetime.datetime.fromtimestamp(first), datetime.datetime.fromtimestamp(last))
