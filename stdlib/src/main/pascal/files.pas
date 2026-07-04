{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit Files;

// Blaise RTL — directory searching.
//
// TFileSearch is a small stateful iterator over the entries of one directory
// that match a glob pattern.  It replaces the flat FindFirst/FindNext/FindClose
// idiom (and its numeric return codes) with an object whose lifetime owns the
// underlying directory handle:
//
//   Search := TFileSearch.Create('src/*.pas');
//   try
//     while Search.Next do
//       WriteLn(Search.Name, ' ', Search.Size);
//   finally
//     Search.Free;   { closes the directory handle — no FindClose to forget }
//   end;
//
// Platform independence: the object holds only ordinary Pascal fields (a
// string Name, Int64 Size/Time, a TFileAttrs set).  All OS-specific state —
// the DIR* cursor and the per-target struct dirent / struct stat layouts —
// lives behind the rtl.platform underscore ABI (_DirOpen/_DirNextName/
// _DirClose/_StatEntry), so nothing platform-specific leaks into this unit.

interface

type
  { A single normalised, platform-independent file attribute.  On POSIX:
    faDirectory/faReadOnly/faSymLink come from the entry's mode (faSymLink via
    lstat, so a symlink is flagged even when it points at a directory);
    faHidden from a leading '.' in the name; faSysFile marks a "special" file
    -- a FIFO, socket or character/block device (matching FILE_ATTRIBUTE_SYSTEM
    on a future Windows port). }
  TFileAttr  = (faDirectory, faReadOnly, faHidden, faSymLink, faSysFile);
  TFileAttrs = set of TFileAttr;

  { One directory entry, as a self-contained value.  A TFileSearch keeps a
    single one of these as its cursor and refreshes it on each Next; copying
    it out (into a `for .. in` loop variable, say) captures that entry
    independently of where the search advances to afterwards. }
  TFileEntry = record
    Name: string;      { entry name only, no directory part }
    Size: Int64;       { size in bytes (0 for directories) }
    Time: Int64;       { mtime, Unix epoch seconds (as FileAge) }
    Attr: TFileAttrs;

    { Convenience attribute tests — prefer these to `faX in Entry.Attr` at the
      call site: each reads Attr into a local before the `in`, which is both a
      tidy API and a guard against a native-backend miscompile of set
      membership on a field. }
    function IsDirectory: Boolean;   { a sub-directory }
    function IsSymLink:   Boolean;   { a symbolic link }
    function IsSpecial:   Boolean;   { a FIFO, socket or char/block device }
  end;

  { TFileSearch — iterate the entries of one directory matching a glob.

    The pattern's final path segment is the glob mask ('*' and '?' are the
    wildcards; everything else is literal); the leading part, if any, is the
    directory to scan.  'src/*.pas' scans 'src' for '*.pas'; '*.pas' scans the
    current directory.  '.' and '..' are never returned.

    AFilter restricts results by attribute: [] returns every matching entry,
    while a non-empty set returns only entries sharing at least one attribute
    with it — e.g. [faDirectory] yields sub-directories only. }
  TFileSearch = class
  private
    FHandle: Pointer;      { opaque DIR*; nil once the search is exhausted }
    FDir:    string;       { directory being scanned (never empty; '.' default) }
    FMask:   string;       { glob applied to each entry's name }
    FFilter: TFileAttrs;
    FEntry:  TFileEntry;   { the cursor: the current entry that Current and the
                             scalar Name/Size/Time/Attr views all read from }
    procedure InitSearch(const APattern: string);
    function  GetName: string;
    function  GetSize: Int64;
    function  GetTime: Int64;
    function  GetAttr: TFileAttrs;
    function  GetCurrent: TFileEntry;
  public
    constructor Create(const APattern: string); overload;
    constructor Create(const APattern: string; AFilter: TFileAttrs); overload;
    destructor Destroy; override;

    { Advance to the next matching entry.  Returns True and refreshes the
      cursor (Current / Name / Size / Time / Attr), or False when the
      directory is exhausted. }
    function Next: Boolean;

    { Enumerator protocol so `for E in TFileSearch.Create(...)` works: the
      search is its own single-pass enumerator.  MoveNext is Next under
      another name; Current is the cursor entry. }
    function GetEnumerator: TFileSearch;
    function MoveNext: Boolean;

    { The whole current entry as a copyable value — the `for .. in` element. }
    property Current: TFileEntry read GetCurrent;

    { Scalar views of the cursor, for the classic `while S.Next do ... S.Name`
      style.  All read-only; each delegates to the current entry. }
    property Name: string     read GetName;   { entry name only, no directory part }
    property Size: Int64      read GetSize;   { size in bytes (0 for directories) }
    property Time: Int64      read GetTime;   { mtime, Unix epoch seconds (as FileAge) }
    property Attr: TFileAttrs read GetAttr;

    { Cursor attribute tests, for the `while S.Next do if S.IsDirectory` style —
      the same helpers TFileEntry exposes, delegated to the current entry. }
    function IsDirectory: Boolean;
    function IsSymLink:   Boolean;
    function IsSpecial:   Boolean;
  end;

implementation

{ rtl.platform underscore ABI — see rtl.platform.posix.pas. }
function  _DirOpen(Path: Pointer): Pointer;                external name '_DirOpen';
function  _DirNextName(Cursor: Pointer): Pointer;          external name '_DirNextName';
procedure _DirClose(Cursor: Pointer);                      external name '_DirClose';
function  _StatEntry(Path: Pointer; out ASize, AMtime: Int64;
  out AAttr: Integer): Integer;                            external name '_StatEntry';

const
  { A bare '[]' literal has no set context when assigned to a field, so route
    empty-set assignments through this typed const. }
  NO_ATTRS: TFileAttrs = [];
  { Normalised attribute bits returned by _StatEntry.AAttr. }
  ATTR_DIRECTORY = $1;
  ATTR_READONLY  = $2;
  ATTR_SYMLINK   = $4;
  ATTR_SYSFILE   = $8;
  BYTE_SLASH = 47;   { '/' }
  BYTE_DOT   = 46;   { '.' }
  BYTE_STAR  = 42;   { '*' }
  BYTE_QUERY = 63;   { '?' }

{ GlobMatch — classic linear glob matcher with single-star backtracking.
  '*' matches any run (including empty); '?' matches exactly one byte; every
  other byte is literal.  Byte-exact, so case-sensitive, matching POSIX. }
function GlobMatch(const Pat, Name: string): Boolean;
var
  P, N, Star, Mark, PLen, NLen: Integer;
begin
  PLen := Length(Pat);
  NLen := Length(Name);
  P := 0; N := 0;
  Star := -1; Mark := 0;
  while N < NLen do
  begin
    if (P < PLen) and ((Pat[P] = BYTE_QUERY) or (Pat[P] = Name[N])) then
    begin
      P := P + 1; N := N + 1;
    end
    else if (P < PLen) and (Pat[P] = BYTE_STAR) then
    begin
      Star := P; Mark := N; P := P + 1;   { remember the star, match zero so far }
    end
    else if Star >= 0 then
    begin
      P := Star + 1; Mark := Mark + 1; N := Mark;   { extend the star by one byte }
    end
    else
    begin
      Result := False; Exit;
    end;
  end;
  { trailing stars in the pattern still match the empty remainder }
  while (P < PLen) and (Pat[P] = BYTE_STAR) do
    P := P + 1;
  Result := P = PLen;
end;

{ TFileEntry attribute tests.  Each copies Attr into a local set before the
  `in` test: reading it straight off the field (faX in Attr) is miscompiled by
  the native backend, and the local also keeps the helper cheap and clear. }
function TFileEntry.IsDirectory: Boolean;
var A: TFileAttrs;
begin
  A := Attr;
  Result := faDirectory in A;
end;

function TFileEntry.IsSymLink: Boolean;
var A: TFileAttrs;
begin
  A := Attr;
  Result := faSymLink in A;
end;

function TFileEntry.IsSpecial: Boolean;
var A: TFileAttrs;
begin
  A := Attr;
  Result := faSysFile in A;
end;

procedure TFileSearch.InitSearch(const APattern: string);
var
  I, Slash: Integer;
begin
  { Split APattern into directory + mask at the last '/'. }
  Slash := -1;
  for I := 0 to Length(APattern) - 1 do
    if APattern[I] = BYTE_SLASH then
      Slash := I;

  if Slash < 0 then
  begin
    FDir  := '.';
    FMask := APattern;
  end
  else
  begin
    if Slash = 0 then
      FDir := '/'                             { pattern like '/foo' -> root }
    else
      FDir := Copy(APattern, 0, Slash);
    FMask := Copy(APattern, Slash + 1, Length(APattern) - Slash - 1);
  end;

  if FMask = '' then
    FMask := '*';                             { trailing '/' -> match everything }

  FHandle := _DirOpen(Pointer(FDir));         { nil on failure -> Next returns False }
end;

constructor TFileSearch.Create(const APattern: string);
begin
  FFilter := NO_ATTRS;
  InitSearch(APattern);
end;

constructor TFileSearch.Create(const APattern: string; AFilter: TFileAttrs);
begin
  FFilter := AFilter;
  InitSearch(APattern);
end;

destructor TFileSearch.Destroy;
begin
  if FHandle <> nil then
  begin
    _DirClose(FHandle);
    FHandle := nil;
  end;
  inherited Destroy();
end;

function TFileSearch.Next: Boolean;
var
  NamePtr:  Pointer;
  Nm:       string;
  FullPath: string;
  A:        Integer;
  Sz, Mt:   Int64;
  Attrs:    TFileAttrs;
begin
  if FHandle = nil then
  begin
    Result := False; Exit;
  end;

  while True do
  begin
    NamePtr := _DirNextName(FHandle);
    if NamePtr = nil then
    begin
      Result := False; Exit;                  { stream exhausted }
    end;

    Nm := string(PChar(NamePtr));
    if (Nm = '.') or (Nm = '..') then
      Continue;
    if not GlobMatch(FMask, Nm) then
      Continue;

    { Accumulate the attribute set in a LOCAL, then store it into the cursor
      once below: the native backend miscompiles set mutation applied to a
      set-typed field, whereas "local := local + [elem]" (and a single whole-
      set store) lowers correctly on both native and QBE. }
    FEntry.Name := Nm;
    FEntry.Size := 0;
    FEntry.Time := 0;
    Attrs := NO_ATTRS;
    FullPath := FDir + '/' + Nm;
    if _StatEntry(Pointer(FullPath), Sz, Mt, A) <> 0 then
    begin
      FEntry.Size := Sz;
      FEntry.Time := Mt;
      if (A and ATTR_DIRECTORY) <> 0 then Attrs := Attrs + [faDirectory];
      if (A and ATTR_READONLY)  <> 0 then Attrs := Attrs + [faReadOnly];
      if (A and ATTR_SYMLINK)   <> 0 then Attrs := Attrs + [faSymLink];
      if (A and ATTR_SYSFILE)   <> 0 then Attrs := Attrs + [faSysFile];
    end;
    if (Length(Nm) > 0) and (Nm[0] = BYTE_DOT) then
      Attrs := Attrs + [faHidden];

    { Apply the attribute filter: empty = accept all, else require overlap. }
    if (FFilter <> NO_ATTRS) and ((Attrs * FFilter) = NO_ATTRS) then
      Continue;

    FEntry.Attr := Attrs;
    Result := True;
    Exit;
  end;
end;

function TFileSearch.GetName: string;
begin
  Result := FEntry.Name;
end;

function TFileSearch.GetSize: Int64;
begin
  Result := FEntry.Size;
end;

function TFileSearch.GetTime: Int64;
begin
  Result := FEntry.Time;
end;

function TFileSearch.GetAttr: TFileAttrs;
begin
  Result := FEntry.Attr;
end;

function TFileSearch.GetCurrent: TFileEntry;
begin
  Result := FEntry;
end;

function TFileSearch.IsDirectory: Boolean;
var A: TFileAttrs;
begin
  A := FEntry.Attr;
  Result := faDirectory in A;
end;

function TFileSearch.IsSymLink: Boolean;
var A: TFileAttrs;
begin
  A := FEntry.Attr;
  Result := faSymLink in A;
end;

function TFileSearch.IsSpecial: Boolean;
var A: TFileAttrs;
begin
  A := FEntry.Attr;
  Result := faSysFile in A;
end;

function TFileSearch.GetEnumerator: TFileSearch;
begin
  Result := Self;
end;

function TFileSearch.MoveNext: Boolean;
begin
  Result := Next();
end;

end.
