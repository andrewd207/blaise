{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit runtime.libc.freebsd;

// libc-shaped leaves that are MORE than a raw syscall - they need logic the
// kernel does not provide: env lookup, the libc-style return shapes, the
// hw.ncpu sysctl.  Built on the raw syscalls in runtime.syscall.freebsd.
// Linked only in a static (libc-free) FreeBSD build
// (docs/freebsd-x86_64-backend-design.adoc).  The FreeBSD sibling of
// runtime.libc.linux.
//
// These DEFINE the bare POSIX names (getcwd, getenv, time, waitpid, execvp,
// sysconf) that rtl.platform.posix / runtime.thread import via `external name`,
// so they resolve here instead of FreeBSD's libc.
//
// Deltas from the Linux sibling:
//   * time() has no SYS_time on FreeBSD; it reads CLOCK_REALTIME via
//     clock_gettime and returns tv_sec.
//   * sysconf(CPU count) uses sysctl(hw.ncpu) — FreeBSD has no
//     sched_getaffinity.
// getcwd / getenv / waitpid / execvp are structurally identical (the syscall
// leaf provides sys_getcwd / wait4 / execve / environ on both targets).

interface

uses
  runtime.syscall.freebsd;   { provides `environ`, captured by _start }

{ libc-shaped getcwd: returns Buf on success, nil on error (the raw syscall
  returns 0 / -errno). }
function getcwd(Buf: PChar; Size: Int64): PChar;

{ getenv: linear scan of `environ` for "Name="   returns a pointer to the value
  (just past '='), or nil if not present. }
function getenv(Name: PChar): PChar;

{ time(2): FreeBSD has no SYS_time — read CLOCK_REALTIME and return tv_sec.  If
  T is non-nil the same value is written there (libc's optional out-param). }
function time(T: Pointer): Int64;

{ waitpid via wait4 with a NULL rusage. }
function waitpid(Pid: Integer; Status: Pointer; Options: Integer): Integer;

{ execvp: execve the name with the current `environ` as envp.  No $PATH search
  yet (matches the Linux sibling — the RTL only execs explicit paths). }
function execvp(File_: PChar; Argv: Pointer): Integer;

{ sysconf for the few names the RTL queries - currently only the online CPU
  count (_SC_NPROCESSORS_ONLN, passed as 84 by runtime.thread on every target),
  via sysctl(hw.ncpu). }
function sysconf(Name: Integer): Int64;

{ opendir/readdir/closedir: the libc directory-stream contract rtl.platform.posix
  imports via `external name`, implemented over the raw getdirentries syscall.
  opendir opens the directory O_DIRECTORY and mmaps a small DIR buffer; readdir
  returns a pointer to the next packed dirent (valid only until the next
  readdir/closedir on the same stream), refilling via getdirentries as needed;
  closedir closes the fd and unmaps.  Returns nil / -1 on error, matching libc. }
function opendir(Path: PChar): Pointer;
function readdir(Dirp: Pointer): Pointer;
function closedir(Dirp: Pointer): Integer;

implementation

type
  PPointer = ^Pointer;
  PInt64   = ^Int64;

const
  { The token runtime.thread passes for the CPU-count query.  It is an internal
    RTL contract value (runtime.thread hardcodes 84 on every target), NOT
    FreeBSD's libc _SC_NPROCESSORS_ONLN (58) — we never reach FreeBSD's libc. }
  _SC_NPROCESSORS_ONLN = 84;
  CLOCK_REALTIME       = 0;
  { sysctl MIB for hw.ncpu (FreeBSD sys/sysctl.h): CTL_HW=6, HW_NCPU=3. }
  CTL_HW   = 6;
  HW_NCPU  = 3;

{ --- small freestanding string helpers (no dependency on runtime.str) --- }

function CStrLen(S: PChar): Int64;
var I: Int64;
begin
  I := 0;
  while (S[I] and $FF) <> 0 do I := I + 1;
  Result := I;
end;

{ Compare the "KEY=" prefix of an environ entry against Name (length NLen).
  Returns True when Entry starts with Name immediately followed by '='. }
function EnvKeyMatches(Entry, Name: PChar; NLen: Int64): Boolean;
var I: Int64;
begin
  I := 0;
  while I < NLen do
  begin
    if (Entry[I] and $FF) <> (Name[I] and $FF) then Exit(False);
    if (Entry[I] and $FF) = 0 then Exit(False);
    I := I + 1;
  end;
  Result := (Entry[NLen] and $FF) = Ord('=');
end;

function getcwd(Buf: PChar; Size: Int64): PChar;
var Rc: Int64;
begin
  Rc := sys_getcwd(Buf, Size);
  if Rc < 0 then
    Result := nil
  else
    Result := Buf;
end;

function getenv(Name: PChar): PChar;
var
  Entry: PChar;
  NLen, Off: Int64;
begin
  Result := nil;
  if environ = nil then Exit;
  NLen := CStrLen(Name);
  { environ is a NULL-terminated array of PChar; read the I-th slot as a
    Pointer at environ + I*8 (PPointer deref, the RTL idiom - no [] on a typed
    pointer). }
  Off := 0;
  Entry := PChar(PPointer(Pointer(PChar(environ) + Off))^);
  while Entry <> nil do
  begin
    if EnvKeyMatches(Entry, Name, NLen) then
    begin
      Result := PChar(Pointer(PChar(Entry) + NLen + 1));  { just past '=' }
      Exit;
    end;
    Off := Off + 8;
    Entry := PChar(PPointer(Pointer(PChar(environ) + Off))^);
  end;
end;

function time(T: Pointer): Int64;
var
  Ts: array[0..1] of Int64;   { struct timespec: tv_sec (Int64), tv_nsec (long) }
  Rc: Integer;
  Out_: PInt64;
begin
  Rc := clock_gettime(CLOCK_REALTIME, @Ts[0]);
  if Rc <> 0 then
    Result := -1
  else
    Result := Ts[0];          { tv_sec }
  if (T <> nil) and (Result >= 0) then
  begin
    Out_ := PInt64(T);
    Out_^ := Result;          { libc's optional out-param: *T = tv_sec }
  end;
end;

function waitpid(Pid: Integer; Status: Pointer; Options: Integer): Integer;
begin
  Result := wait4(Pid, Status, Options, nil);
end;

function execvp(File_: PChar; Argv: Pointer): Integer;
begin
  { No PATH search yet: execve the name directly (matches runtime.libc.linux —
    the RTL only execs explicit paths, e.g. system() builds "/bin/sh"). }
  Result := execve(File_, Argv, environ);
end;

const
  O_RDONLY_FBSD    = 0;
  O_DIRECTORY_FBSD = $20000;     { FreeBSD O_DIRECTORY }
  PROT_RW_FBSD     = 3;          { PROT_READ or PROT_WRITE }
  { The FreeBSD mmap wrapper (runtime.syscall.freebsd) translates the Linux
    MAP_ANONYMOUS bit (0x20) to FreeBSD's MAP_ANON, so pass the Linux value. }
  MAP_ANON_PRIV_FBSD = 34;       { MAP_PRIVATE(2) or MAP_ANONYMOUS(32) }
  MAP_FAILED_FBSD    = -1;
  DIR_BUFSZ_FBSD     = 4096;

type
  { DIR object: fd + getdirentries buffer + walk cursor, in one mmap. }
  TDirStreamFBSD = record
    Fd:     Int64;
    BufPos: Int64;
    BufLen: Int64;
    Buf:    array[0..4095] of Byte;   { DIR_BUFSZ_FBSD bytes }
  end;
  PDirStreamFBSD = ^TDirStreamFBSD;

function opendir(Path: PChar): Pointer;
var
  Fd: Integer;
  P:  Pointer;
  D:  PDirStreamFBSD;
begin
  Fd := open(Path, O_RDONLY_FBSD or O_DIRECTORY_FBSD, 0);
  if Fd < 0 then Exit(nil);
  P := mmap(nil, SizeOf(TDirStreamFBSD), PROT_RW_FBSD, MAP_ANON_PRIV_FBSD, -1, 0);
  if (P = nil) or (PtrUInt(P) = PtrUInt(MAP_FAILED_FBSD)) then
  begin
    close(Fd);
    Exit(nil);
  end;
  D := PDirStreamFBSD(P);
  D^.Fd     := Fd;
  D^.BufPos := 0;
  D^.BufLen := 0;
  Result := P;
end;

function readdir(Dirp: Pointer): Pointer;
var
  D:      PDirStreamFBSD;
  Rec:    PChar;
  RecLen: Integer;
  R:      Int64;
begin
  D := PDirStreamFBSD(Dirp);
  if D = nil then Exit(nil);
  if D^.BufPos >= D^.BufLen then
  begin
    R := getdirentries(Integer(D^.Fd), @D^.Buf[0], DIR_BUFSZ_FBSD, nil);
    if R <= 0 then Exit(nil);      { 0 = end of directory, <0 = error }
    D^.BufLen := R;
    D^.BufPos := 0;
  end;
  Rec := PChar(@D^.Buf[0]) + D^.BufPos;
  { d_reclen is a little-endian u16 at byte 16 of struct dirent. }
  RecLen := (Rec[16] and $FF) or ((Rec[17] and $FF) shl 8);
  D^.BufPos := D^.BufPos + RecLen;
  Result := Rec;
end;

function closedir(Dirp: Pointer): Integer;
var
  D: PDirStreamFBSD;
begin
  D := PDirStreamFBSD(Dirp);
  if D = nil then Exit(-1);
  close(Integer(D^.Fd));
  munmap(Dirp, SizeOf(TDirStreamFBSD));
  Result := 0;
end;

function sysconf(Name: Integer): Int64;
var
  Mib: array[0..1] of Integer;   { the two-element MIB: CTL_HW, HW_NCPU }
  NCpu: Integer;
  OldLen: Int64;                 { size_t }
  Rc: Integer;
begin
  if Name = _SC_NPROCESSORS_ONLN then
  begin
    Mib[0] := CTL_HW;
    Mib[1] := HW_NCPU;
    NCpu := 0;
    OldLen := SizeOf(NCpu);      { 4 }
    Rc := sysctl(@Mib[0], 2, @NCpu, @OldLen, nil, 0);
    if (Rc <> 0) or (NCpu < 1) then
      Result := 1                { fall back to single CPU on error }
    else
      Result := NCpu;
  end
  else
    Result := -1;
end;

end.
