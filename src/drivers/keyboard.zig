const root = @import("root");
const vga = root.vga;
const port_io = @import("../arch/port.zig");
const isr_mod = @import("../arch/isr.zig");

const KB_DATA: u16 = 0x60;
const KB_STATUS: u16 = 0x64;

const RING_SIZE: usize = 64;
var scancode_ring: [RING_SIZE]u8 = undefined;
var ring_head: usize = 0;
var ring_tail: usize = 0;

var shift_pressed: bool = false;
var caps_lock: bool = false;
var ctrl_pressed: bool = false;

fn waitInput() void {
    var timeout: u32 = 0;
    while (timeout < 100000) : (timeout += 1) {
        if ((port_io.inb(KB_STATUS) & 2) == 0) return;
    }
}

fn waitOutput() bool {
    var timeout: u32 = 0;
    while (timeout < 100000) : (timeout += 1) {
        if ((port_io.inb(KB_STATUS) & 1) != 0) return true;
    }
    return false;
}

pub fn init() void {
    const init_st = port_io.inb(KB_STATUS);
    if (init_st == 0xFF) {
        // No physical 8042 PS/2 controller present on motherboard
        return;
    }

    // Flush any pending data from previous BIOS/SMM operations
    var flush_cnt: u32 = 0;
    while ((port_io.inb(KB_STATUS) & 1) != 0 and flush_cnt < 1000) : (flush_cnt += 1) {
        _ = port_io.inb(KB_DATA);
    }

    // Enable first PS/2 port (keyboard)
    waitInput();
    port_io.outb(KB_STATUS, 0xAE);

    // Enable second PS/2 port (mouse)
    waitInput();
    port_io.outb(KB_STATUS, 0xA8);

    // Read controller configuration byte
    waitInput();
    port_io.outb(KB_STATUS, 0x20);
    var config: u8 = 0x45;
    if (waitOutput()) {
        config = port_io.inb(KB_DATA);
    }

    // Enable keyboard interrupt (bit 0 = 1), translation (bit 6 = 1), disable clock disable (bit 4 = 0)
    config = (config | 0x01 | 0x40) & ~@as(u8, 0x10);

    waitInput();
    port_io.outb(KB_STATUS, 0x60);
    waitInput();
    port_io.outb(KB_DATA, config);

    // Flush buffer again
    flush_cnt = 0;
    while ((port_io.inb(KB_STATUS) & 1) != 0 and flush_cnt < 1000) : (flush_cnt += 1) {
        _ = port_io.inb(KB_DATA);
    }

    isr_mod.registerIrq(1, irqHandler);
}

fn irqHandler(_: *isr_mod.InterruptFrame) void {
    // Drain all pending keyboard bytes. Status bit 5 = 1 means mouse data.
    // Bounded: a controller that keeps OBF asserted (or a glitchy one that
    // never clears it) would otherwise spin forever with interrupts disabled,
    // hanging the whole machine. 16 covers every legitimate burst.
    var drained: u8 = 0;
    while (drained < 16) : (drained += 1) {
        const status = port_io.inb(KB_STATUS);
        if ((status & 0x01) == 0) break; // output buffer empty
        if ((status & 0x20) != 0) {
            // Mouse data arrived on 8042: drain it so 8042 buffer is never stuck!
            _ = port_io.inb(KB_DATA);
            break;
        }

        const scancode = port_io.inb(KB_DATA);
        pushScancode(scancode);
    }
}

// Track Ctrl at enqueue time too. A computing task may never drain the ring.
var irq_ctrl = false;
pub fn pushScancode(scancode: u8) void {
    if (scancode & 0x7f == 0x1d) irq_ctrl = scancode == 0x1d;
    if (irq_ctrl and scancode == 0x2e and @import("../kernel/signals.zig").interruptForeground()) return;
    const next = (ring_head + 1) % RING_SIZE;
    if (next != ring_tail) {
        scancode_ring[ring_head] = scancode;
        ring_head = next;
    }
}

/// Inject an already-decoded character (USB HID path). The ring carries the
/// same values pollKey() hands out: ASCII for printable keys, KEY_* specials.
pub fn injectChar(ch: u8) void {
    pushKey(ch);
}

fn readScancode() ?u8 {
    if (ring_head == ring_tail) return null;
    const sc = scancode_ring[ring_tail];
    ring_tail = (ring_tail + 1) % RING_SIZE;
    return sc;
}

const KEY_BUF_SIZE: usize = 64;
var direct_key_ring: [KEY_BUF_SIZE]u8 = undefined;
var direct_key_head: usize = 0;
var direct_key_tail: usize = 0;

pub fn pushKey(ch: u8) void {
    if (ch == 3 and @import("../kernel/signals.zig").interruptForeground()) return;
    if (ch == 0) return;
    const next = (direct_key_head + 1) % KEY_BUF_SIZE;
    if (next != direct_key_tail) {
        direct_key_ring[direct_key_head] = ch;
        direct_key_head = next;
    }
}

pub fn flush() void {
    ring_head = 0;
    ring_tail = 0;
    direct_key_head = 0;
    direct_key_tail = 0;
}

var e0_prefix: bool = false;

pub const KEY_UP: u8 = 0x80;
pub const KEY_DOWN: u8 = 0x81;
pub const KEY_LEFT: u8 = 0x82;
pub const KEY_RIGHT: u8 = 0x83;
pub const KEY_TAB: u8 = 0x84;
pub const KEY_PAGE_UP: u8 = 0x85;
pub const KEY_PAGE_DOWN: u8 = 0x86;
pub const KEY_HOME: u8 = 0x87;
pub const KEY_END: u8 = 0x88;
pub const KEY_DELETE: u8 = 0x89;
pub const KEY_INSERT: u8 = 0x8A;

pub const KEY_F1: u8 = 0x90;
pub const KEY_F2: u8 = 0x91;
pub const KEY_F3: u8 = 0x92;
pub const KEY_F4: u8 = 0x93;
pub const KEY_F5: u8 = 0x94;
pub const KEY_F6: u8 = 0x95;
pub const KEY_F7: u8 = 0x96;
pub const KEY_F8: u8 = 0x97;
pub const KEY_F9: u8 = 0x98;
pub const KEY_F10: u8 = 0x99;

pub fn pollKey() ?u8 {
    // 1. Check directly queued keys (e.g. from USB keyboard)
    if (direct_key_head != direct_key_tail) {
        const k = direct_key_ring[direct_key_tail];
        direct_key_tail = (direct_key_tail + 1) % KEY_BUF_SIZE;
        return k;
    }

    // 2. Poll USB subsystem
    @import("usb.zig").poll();

    if (direct_key_head != direct_key_tail) {
        const k = direct_key_ring[direct_key_tail];
        direct_key_tail = (direct_key_tail + 1) % KEY_BUF_SIZE;
        return k;
    }

    // 3. Process PS/2 keyboard scancodes
    while (true) {
        const sc = readScancode() orelse return null;

        if (sc == 0xE0) {
            e0_prefix = true;
            continue;
        }

        if (e0_prefix) {
            e0_prefix = false;
            if (sc & 0x80 != 0) {
                if (sc & 0x7F == 0x1D) {
                    ctrl_pressed = false;
                }
                handleKeyRelease(sc & 0x7F);
                continue;
            }
            if (sc == 0x1D) {
                ctrl_pressed = true;
                continue;
            }
            return switch (sc) {
                0x48 => KEY_UP,
                0x50 => KEY_DOWN,
                0x4B => KEY_LEFT,
                0x4D => KEY_RIGHT,
                0x09 => KEY_TAB,
                0x49 => KEY_PAGE_UP,
                0x51 => KEY_PAGE_DOWN,
                0x47 => KEY_HOME,
                0x4F => KEY_END,
                0x53 => KEY_DELETE,
                0x52 => KEY_INSERT,
                else => 0,
            };
        }

        if (sc & 0x80 != 0) {
            handleKeyRelease(sc & 0x7F);
            continue;
        }
        return scancodeToAscii(sc);
    }
}

fn handleKeyRelease(sc: u8) void {
    if (sc == 0x2A or sc == 0x36) {
        shift_pressed = false;
    } else if (sc == 0x1D) {
        ctrl_pressed = false;
    }
}

fn scancodeToAscii(sc: u8) u8 {
    if (sc == 0x2A or sc == 0x36) {
        shift_pressed = true;
        return 0;
    }
    if (sc == 0x3A) {
        caps_lock = !caps_lock;
        return 0;
    }
    if (sc == 0x1D) {
        ctrl_pressed = true;
        return 0;
    }

    var base: u8 = 0;
    switch (sc) {
        0x01 => base = 0x1B, // Escape
        0x02 => base = '1',
        0x03 => base = '2',
        0x04 => base = '3',
        0x05 => base = '4',
        0x06 => base = '5',
        0x07 => base = '6',
        0x08 => base = '7',
        0x09 => base = '8',
        0x0A => base = '9',
        0x0B => base = '0',
        0x0C => base = '-',
        0x0D => base = '=',
        0x0E => base = 0x08,
        0x0F => base = '\t',
        0x10 => base = 'q',
        0x11 => base = 'w',
        0x12 => base = 'e',
        0x13 => base = 'r',
        0x14 => base = 't',
        0x15 => base = 'y',
        0x16 => base = 'u',
        0x17 => base = 'i',
        0x18 => base = 'o',
        0x19 => base = 'p',
        0x1A => base = '[',
        0x1B => base = ']',
        0x1C => base = '\n',
        0x1E => base = 'a',
        0x1F => base = 's',
        0x20 => base = 'd',
        0x21 => base = 'f',
        0x22 => base = 'g',
        0x23 => base = 'h',
        0x24 => base = 'j',
        0x25 => base = 'k',
        0x26 => base = 'l',
        0x27 => base = ';',
        0x28 => base = '\'',
        0x29 => base = '`',
        0x2B => base = '\\',
        0x2C => base = 'z',
        0x2D => base = 'x',
        0x2E => base = 'c',
        0x2F => base = 'v',
        0x30 => base = 'b',
        0x31 => base = 'n',
        0x32 => base = 'm',
        0x33 => base = ',',
        0x34 => base = '.',
        0x35 => base = '/',
        0x39 => base = ' ',
        0x3B...0x44 => return KEY_F1 + (sc - 0x3B),
        else => return 0,
    }

    // Ctrl + letter produces the classic control character (nano, shell, etc.).
    if (ctrl_pressed) {
        if (base >= 'a' and base <= 'z') return base & 0x1F;
        if (base == '[') return 0x1B; // Ctrl+[ = ESC
        return 0;
    }

    const is_letter = (base >= 'a' and base <= 'z');
    if (is_letter) {
        if (shift_pressed != caps_lock) {
            return base - 32;
        }
        return base;
    }

    if (shift_pressed) {
        return shiftToAscii(base);
    }
    return base;
}

fn shiftToAscii(ch: u8) u8 {
    return switch (ch) {
        '1' => '!',
        '2' => '@',
        '3' => '#',
        '4' => '$',
        '5' => '%',
        '6' => '^',
        '7' => '&',
        '8' => '*',
        '9' => '(',
        '0' => ')',
        '-' => '_',
        '=' => '+',
        '[' => '{',
        ']' => '}',
        '\\' => '|',
        ';' => ':',
        '\'' => '"',
        '`' => '~',
        ',' => '<',
        '.' => '>',
        '/' => '?',
        else => ch,
    };
}

pub fn readLine(buf: []u8, max_len: usize) usize {
    var pos: usize = 0;
    while (pos < max_len) {
        if (pollKey()) |ch| {
            if (ch == '\n' or ch == '\r') {
                vga.putChar('\n');
                return pos;
            } else if (ch == 0x08) {
                if (pos > 0) {
                    pos -= 1;
                    vga.putChar(0x08);
                    vga.putChar(' ');
                    vga.putChar(0x08);
                }
            } else if (ch >= 0x20) {
                buf[pos] = ch;
                pos += 1;
                vga.putChar(ch);
            }
        } else {
            asm volatile ("hlt");
        }
    }
    return pos;
}

pub fn hasKey() bool {
    return (direct_key_head != direct_key_tail) or (ring_head != ring_tail);
}

pub fn setLeds(num_lock_on: bool, caps_lock_on: bool, scroll_lock_on: bool) void {
    const init_st = port_io.inb(KB_STATUS);
    if (init_st == 0xFF) return;

    var led_byte: u8 = 0;
    if (scroll_lock_on) led_byte |= 0x01;
    if (num_lock_on) led_byte |= 0x02;
    if (caps_lock_on) led_byte |= 0x04;

    waitInput();
    port_io.outb(KB_DATA, 0xED);
    if (waitOutput()) _ = port_io.inb(KB_DATA);

    waitInput();
    port_io.outb(KB_DATA, led_byte);
    if (waitOutput()) _ = port_io.inb(KB_DATA);
}
