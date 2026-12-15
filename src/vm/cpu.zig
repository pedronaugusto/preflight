//! The test machine's host side's one look at the CPU past std's checked layer: CPUID, which
//! says what the CPU is as the CPU itself does (std reads it for the native target and keeps
//! the call to itself), here and nowhere else on the host side.
const std = @import("std");
const builtin = @import("builtin");

/// Whether the CPU's TSC is invariant, as the CPU says (CPUID leaf 0x80000007, EDX bit 8),
/// which a hypervisor passes on to its guest when the host's is: the bit Linux shows as
/// `nonstop_tsc`.
pub fn invariantTsc() bool {
    return if (builtin.target.cpu.arch == .x86_64) said(cpuid(0x80000000).eax, cpuid(0x80000007).edx) else false;
}

/// What the CPU said: its highest extended leaf, and leaf 0x80000007's EDX, read only where
/// the CPU has that leaf.
fn said(highest_extended: u32, power_management: u32) bool {
    return highest_extended >= 0x80000007 and power_management & (1 << 8) != 0;
}

const Cpuid = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

fn cpuid(leaf: u32) Cpuid {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
          [_] "={edx}" (edx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (@as(u32, 0)),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

test "the TSC is invariant where the CPU has the power-management leaf and sets its bit 8" {
    try std.testing.expect(said(0x80000008, 1 << 8));
    try std.testing.expect(!said(0x80000008, 0));
    // A CPU without the leaf says nothing of it, whatever the register held.
    try std.testing.expect(!said(0x80000004, 1 << 8));
}
