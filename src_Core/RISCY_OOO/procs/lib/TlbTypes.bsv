
// Copyright (c) 2017 Massachusetts Institute of Technology
//
// Permission is hereby granted, free of charge, to any person
// obtaining a copy of this software and associated documentation
// files (the "Software"), to deal in the Software without
// restriction, including without limitation the rights to use, copy,
// modify, merge, publish, distribute, sublicense, and/or sell copies
// of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be
// included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
// EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS
// BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN
// ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
// CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

`include "ProcConfig.bsv"

import Vector::*;
import Types::*;
import ProcTypes::*;

// processor req/resp with I/D TLB
typedef struct{
    Addr  addr;
    Bool  write;
    Bool  cacheManagement; // Check load permissions and report store faults.
    Bool  capStore;
    Bool  potentialCapLoad;
} TlbReq deriving(Eq, Bits, FShow);
typedef enum { CapLoadClear, CapLoadPreserve, CapLoadTrap } CapLoadMode
    deriving(Bits, Eq, FShow);

typedef Tuple3#(Addr, Maybe#(PTEException), CapLoadMode) TlbResp;

// non-blocking DTLB
typedef `DTLB_REQ_NUM DTlbReqNum;
typedef Bit#(TLog#(DTlbReqNum)) DTlbReqIdx;

// non-blocking L2 TLB
typedef `L2TLB_REQ_NUM L2TlbReqNum;
typedef Bit#(TLog#(L2TlbReqNum)) L2TlbReqIdx;

// Only for Sv39
typedef 27 VpnSz;
typedef Bit#(VpnSz) Vpn;
typedef 44 PpnSz;
typedef Bit#(PpnSz) Ppn;
typedef 12 PageOffsetSz; // 4KB basic page
typedef Bit#(PageOffsetSz) PageOffset;
typedef 9 VpnIdxSz; // Vpn is broken down to 3 indexes to 3 levels of page table
typedef Bit#(VpnIdxSz) VpnIdx;
typedef Bit#(2) PageWalkLevel; // 2: 1GB page, 1: 2MB page, 0: 4KB page
typedef 3 NumPageWalkLevels;
PageWalkLevel maxPageWalkLevel = fromInteger(valueof(NumPageWalkLevels) - 1);

typedef struct {
    Bool dirty;
    Bool accessed;
    Bool global;
    Bool user;
    Bool executable;
    Bool writable;
    Bool readable;
} PTEType deriving (Bits, Eq, FShow);

typedef struct {
    Bit#(5) reserved_hi; // PTE[63:59]
    Bool yd; // Y when generation checking is disabled
    Bool yw;
    Bool yrg;
    Bool yr;
    Bit#(1) reserved_lo; // PTE[54]
} PTEUpperType deriving (Bits, Eq, FShow);

typedef struct {
    PTEUpperType pteUpperType;
    Ppn ppn;
    Bit#(2) reserved_sw; // reserved for supervisor software
    PTEType pteType;
    Bool valid;
} PTESv39 deriving(Bits, Eq, FShow);

// TLB entry
typedef struct {
    Vpn           vpn;
    Ppn           ppn;
    PTEType       pteType;
    PTEUpperType  pteUpperType;
    PageWalkLevel level;
    Asid          asid;
} TlbEntry deriving (Bits, Eq, FShow);

// SV39 translate
function Vpn getVpn(Addr addr) = addr[38:12];

function PageOffset getPageOffset(Addr addr) = truncate(addr);

// All the upper bits should be equal for a valid SV39 virtual address.
function Bool validVirtualAddress(Addr addr) =  (addr[63:39] == signExtend(addr[38]));

function Addr getPTBaseAddr(Ppn basePpn);
    PageOffset offset = 0;
    return zeroExtend({basePpn, offset});
endfunction

`ifdef SECURITY
// Check if an access from enclave or security monitor is out of its protection
// domain. This should always return false for normal program or OS, becuase in
// vminfo of OS/normal program, evbase = 0xfff...fff and evmask = 0
function Bool outOfProtectionDomain(VMInfo vm_info, Addr vaddr);
    // Default value for when the program requiring the translation is not protected
    if (vm_info.sanctum_evbase == maxBound && vm_info.sanctum_evmask == 0) return False;
    // If it is protected, then the size of the protection domain is a power of
    // 2 starting at sanctum_evbase
    else return ((vaddr & vm_info.sanctum_evmask) != vm_info.sanctum_evbase );
endfunction

// get the bitmask for accessed DRAM regions
// FIXME This code assumes 64 x 32MB regions
function Addr getAddrRegions(Addr addr, Bool isLeaf, PageWalkLevel level) provisos (
    Add#(0, 6, `LOG_DRAM_REGION_NUM), // 6 regions
    Add#(0, 25, `LOG_DRAM_REGION_SIZE) // 25 regions
);
    Addr res = (1 << (addr[30:25]));
    if (isLeaf && (level == 2)) begin // giga pages cross multiple regions
        res = ((addr[30] == 1'b1) ? 64'hFFFFFFFF00000000 : 64'h00000000FFFFFFFF); // Assume 64 x 32-MB regions
    end
    return res;
endfunction
`endif

function Addr getPTEAddr(Addr baseAddr, Vpn vpn, PageWalkLevel level);
    Vector#(NumPageWalkLevels, VpnIdx) vpnVec = unpack(vpn); // index 0 is LSB
    return baseAddr + (zeroExtend(vpnVec[level]) << 3); // PTE is 2^3 bytes
endfunction

function Bool isLeafPTE(PTEType t);
    return t.executable || t.readable || t.writable;
endfunction

function Bool isMalformedPTE(PTEType t, PTEUpperType ut, Bool yrgEnabled);
    Bool fault = False;
    // check PTE itself is well-formed or not
    if (ut.reserved_hi != 0 || ut.reserved_lo != 0 ||
        (!yrgEnabled && (ut.yw || ut.yrg || ut.yr))) begin
        fault = True; // reserved-zero bits are set
    end
    if(t.writable && !t.readable) begin
        fault = True; // page writable but not readable
    end
    if(!t.readable && !t.executable) begin
        // PTE is non-leaf
        if (t.user || t.dirty || t.accessed) begin
            fault = True; // These bits are reserved for non-leaves
        end
        if (ut.yd || ut.yw || ut.yrg || ut.yr) begin
            fault = True; // These bits are reserved for non-leaves
        end
    end
    return fault;
endfunction

function Addr translate(Addr addr, Ppn ppn, PageWalkLevel level);
    return zeroExtend(case (level)
        0: {ppn, getPageOffset(addr)}; // 4KB page
        1: {ppn[43:9], addr[20:0]};   // 2MB page
        2: {ppn[43:18], addr[29:0]};  // 1GB page
        default: 0; // should not happen
    endcase);
endfunction

function Vpn getMaskedVpn(Vpn vpn, PageWalkLevel level);
    return (case (level)
        0: (vpn);
        1: ((vpn >> 9) << 9);   // 2MB mask
        2: ((vpn >> 18) << 18); // 1GB mask
        default: 0; // should not happen
    endcase);
endfunction

function Ppn getMaskedPpn(Ppn ppn, PageWalkLevel level);
    return (case (level)
        0: (ppn);
        1: ((ppn >> 9) << 9);   // 2MB mask
        2: ((ppn >> 18) << 18); // 1GB mask
        default: 0; // should not happen
    endcase);
endfunction

function Bool isPpnAligned(Ppn ppn, PageWalkLevel level);
    return (case(level)
        0: True;
        1: (ppn[8:0] == 0);
        2: (ppn[17:0] == 0);
        default: False;
    endcase);
endfunction

typedef enum {
    InstFetch,
    DataLoad,
    DataStore // also contain DataLoad
} TlbAccessType deriving(Bits, Eq, FShow);

typedef struct {
    Bool allowed;
    PTEException excCode; // Only defined if !allowed
    CapLoadMode capLoadMode;
} TlbPermissionCheck deriving (Bits, Eq, FShow);

function TlbPermissionCheck hasVMPermission(
    VMInfo vm_info,
    PTEType pte, PTEUpperType rvy,
    Ppn ppn, PageWalkLevel level,
    TlbAccessType access,
    Bool capStore, Bool potentialCapLoad
);
    Bool userOK = pte.user ?
                  (vm_info.prv != prvS || (access != InstFetch && vm_info.userAccessibleByS)) :
                  vm_info.prv != prvU;
    Exception pageFault = case (access)
        InstFetch: excInstPageFault;
        DataLoad: excLoadPageFault;
        DataStore: excStorePageFault;
    endcase;

    Bool valid = vm_info.sv39 && userOK && isPpnAligned(ppn, level) &&
                 !isMalformedPTE(pte, rvy, vm_info.yrgEnabled);
    Bool ordinaryPermission = pte.accessed && (case (access)
        InstFetch: pte.executable;
        DataLoad: pte.readable || (pte.executable && vm_info.exeReadable);
        DataStore: pte.readable && pte.writable && pte.dirty;
    endcase);

    Bool tagWrite = access == DataStore && capStore;
    Bool tagWriteAllowed = vm_info.yrgEnabled ? rvy.yw : rvy.yd;
    // Sail's TestRIG profile disables hardware dirty-bit updates.
    Bool needsYD = tagWrite && vm_info.yrgEnabled && !rvy.yd;

    CapLoadMode loadMode = CapLoadPreserve;
    if (potentialCapLoad) begin
        if (!vm_info.yrgEnabled) begin
            loadMode = rvy.yd ? CapLoadPreserve : CapLoadClear;
        end else if (!rvy.yr) begin
            loadMode = rvy.yrg ? CapLoadPreserve : CapLoadClear;
        end else begin
            Bit#(1) generation = pte.user ? vm_info.globalCapLoadGenU : vm_info.globalCapLoadGenS;
            if (pack(rvy.yrg) != generation) loadMode = CapLoadTrap;
        end
    end

    // The capability write-permission check precedes the ordinary R/W/A/D
    // checks. A required YD update is checked after ordinary permissions.
    Bool tagWriteFault = valid && tagWrite && (!tagWriteAllowed || (ordinaryPermission && needsYD));
    return TlbPermissionCheck {
        allowed: valid && ordinaryPermission && !tagWriteFault,
        excCode: pteExc(tagWriteFault ? excCHERIStorePageFault : pageFault),
        capLoadMode: loadMode
    };
endfunction
