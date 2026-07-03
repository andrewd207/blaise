{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit runtime.libc.linux;

// libc-shaped leaves that are MORE than a raw syscall - they need logic the
// kernel does not provide: PATH/env lookup, the libc-style return shapes, etc.
// Built on the raw syscalls in runtime.syscall.linux.  Linked only in a
// --static (libc-free) build (docs/linux-syscall-migration.adoc).
//
// These DEFINE the bare POSIX names (getcwd, getenv,  ) that rtl.platform.posix
// imports via `external name`, so they resolve here instead of libc.so.6.

interface

uses
  runtime.syscall.linux;   { provides `environ`, captured by _start }

{ libc-shaped getcwd: returns Buf on success, nil on error (the raw syscall
  returns a length / -errno). }
function getcwd(Buf: PChar; Size: Int64): PChar;

{ getenv: linear scan of `environ` for "Name="   returns a pointer to the value
  (just past '='), or nil if not present. }
function getenv(Name: PChar): PChar;

{ time(2) wrapper matching libc's signature (the raw syscall already supports the
  optional out-param, so this just forwards). }
function time(T: Pointer): Int64;

{ waitpid via wait4 with a NULL rusage. }
function waitpid(Pid: Integer; Status: Pointer; Options: Integer): Integer;

{ execvp: search $PATH for File when it has no '/', then execve.  Argv is the
  NULL-terminated argument vector; the current `environ` is passed as envp. }
function execvp(File_: PChar; Argv: Pointer): Integer;

{ sysconf for the few names the RTL queries - currently only the online CPU
  count (_SC_NPROCESSORS_ONLN = 84), via sched_getaffinity + popcount. }
function sysconf(Name: Integer): Int64;

{ opendir/readdir/closedir: the libc directory-stream contract that
  rtl.platform.posix imports via `external name`, implemented over the raw
  getdents64 syscall.  opendir opens the directory O_DIRECTORY and mmaps a
  small DIR buffer; readdir returns a pointer to the next packed dirent (valid
  only until the next readdir/closedir on the same stream), refilling the
  buffer via getdents64 as needed; closedir closes the fd and unmaps.  Returns
  nil / -1 on error, matching libc. }
function opendir(Path: PChar): Pointer;
function readdir(Dirp: Pointer): Pointer;
function closedir(Dirp: Pointer): Integer;

implementation

type
  PPointer = ^Pointer;

const
  _SC_NPROCESSORS_ONLN = 84;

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
begin
  Result := sys_time(T);
end;

function waitpid(Pid: Integer; Status: Pointer; Options: Integer): Integer;
begin
  Result := wait4(Pid, Status, Options, nil);
end;

function execvp(File_: PChar; Argv: Pointer): Integer;
begin
  { No PATH search yet: execve the name directly.  The RTL only execs
    absolute/relative program paths (system() builds "/bin/sh"), so this covers
    the present call sites.  A bare program name resolves only relative to the
    CWD and otherwise fails with the kernel's ENOENT (never a silent wrong
    result); add a $PATH scan here if a bare-name exec call site appears. }
  Result := execve(File_, Argv, environ);
end;

{ Population count of a 1024-bit affinity mask (128 bytes), counting set CPUs. }
function PopCountMask(Mask: PChar; NBytes: Int64): Int64;
var
  I, J, Cnt: Int64;
  B: Integer;
begin
  Cnt := 0;
  I := 0;
  while I < NBytes do
  begin
    B := Mask[I] and $FF;
    J := 0;
    while J < 8 do
    begin
      if (B and (1 shl J)) <> 0 then Cnt := Cnt + 1;
      J := J + 1;
    end;
    I := I + 1;
  end;
  Result := Cnt;
end;

const
  O_RDONLY_LNX    = 0;
  O_DIRECTORY_LNX = $10000;      { Linux O_DIRECTORY }
  PROT_RW         = 3;           { PROT_READ or PROT_WRITE }
  MAP_ANON_PRIV   = 34;          { MAP_PRIVATE(2) or MAP_ANONYMOUS(32) }
  MAP_FAILED_PTR  = -1;
  DIR_BUFSZ       = 4096;

type
  { The DIR object opendir hands back: a fd plus a getdents64 buffer with a
    walk cursor.  Lives in a single mmap so closedir can drop it in one call. }
  TDirStream = record
    Fd:     Int64;
    BufPos: Int64;
    BufLen: Int64;
    Buf:    array[0..4095] of Byte;   { DIR_BUFSZ bytes }
  end;
  PDirStream = ^TDirStream;

function opendir(Path: PChar): Pointer;
var
  Fd: Integer;
  P:  Pointer;
  D:  PDirStream;
begin
  Fd := open(Path, O_RDONLY_LNX or O_DIRECTORY_LNX, 0);
  if Fd < 0 then Exit(nil);
  P := mmap(nil, SizeOf(TDirStream), PROT_RW, MAP_ANON_PRIV, -1, 0);
  if (P = nil) or (PtrUInt(P) = PtrUInt(MAP_FAILED_PTR)) then
  begin
    close(Fd);
    Exit(nil);
  end;
  D := PDirStream(P);
  D^.Fd     := Fd;
  D^.BufPos := 0;
  D^.BufLen := 0;
  Result := P;
end;

function readdir(Dirp: Pointer): Pointer;
var
  D:      PDirStream;
  Rec:    PChar;
  RecLen: Integer;
  R:      Int64;
begin
  D := PDirStream(Dirp);
  if D = nil then Exit(nil);
  if D^.BufPos >= D^.BufLen then
  begin
    R := getdents64(Integer(D^.Fd), @D^.Buf[0], DIR_BUFSZ);
    if R <= 0 then Exit(nil);      { 0 = end of directory, <0 = error }
    D^.BufLen := R;
    D^.BufPos := 0;
  end;
  Rec := PChar(@D^.Buf[0]) + D^.BufPos;
  { d_reclen is a little-endian u16 at byte 16 of struct linux_dirent64. }
  RecLen := (Rec[16] and $FF) or ((Rec[17] and $FF) shl 8);
  D^.BufPos := D^.BufPos + RecLen;
  Result := Rec;
end;

function closedir(Dirp: Pointer): Integer;
var
  D: PDirStream;
begin
  D := PDirStream(Dirp);
  if D = nil then Exit(-1);
  close(Integer(D^.Fd));
  munmap(Dirp, SizeOf(TDirStream));
  Result := 0;
end;

function sysconf(Name: Integer): Int64;
var
  Mask: array[0..127] of Byte;   { 1024 CPUs worth of affinity bits }
  Rc: Integer;
begin
  if Name = _SC_NPROCESSORS_ONLN then
  begin
    Rc := sched_getaffinity(0, 128, @Mask[0]);
    if Rc <= 0 then
      Result := 1                { fall back to single CPU on error }
    else
      Result := PopCountMask(PChar(@Mask[0]), Rc);
    if Result < 1 then Result := 1;
  end
  else
    Result := -1;
end;

end.
