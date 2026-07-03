{
  Example: TFileSearch — directory iteration in Blaise.

  TFileSearch replaces the old flat FindFirst/FindNext/FindClose idiom with
  a stateful iterator whose lifetime owns the directory handle:

      S := TFileSearch.Create('src/*.pas');
      while S.Next() do
        WriteLn(S.Name);
      S.Free();                 // closes the directory — nothing to leak

  Build:  blaise --source examples/filesearch_demo.pas --output /tmp/fsdemo
  Run:    /tmp/fsdemo [directory]     (defaults to '.')
}
program filesearch_demo;

uses
  Files;

{ Render the attribute set as a compact "d r h" flag string. }
function AttrStr(A: TFileAttrs): string;
begin
  Result := '';
  if faDirectory in A then Result := Result + 'd' else Result := Result + '-';
  if faReadOnly  in A then Result := Result + 'r' else Result := Result + '-';
  if faHidden    in A then Result := Result + 'h' else Result := Result + '-';
end;

{ Recursively print a directory tree.  Each level owns its own TFileSearch,
  so nested iteration just works. }
procedure Walk(const Dir: string; Depth: Integer);
var
  S:      TFileSearch;
  Attr:   TFileAttrs;
  Indent: string;
  I:      Integer;
begin
  Indent := '';
  for I := 1 to Depth do
    Indent := Indent + '  ';

  S := TFileSearch.Create(Dir + '/*');
  try
    while S.Next() do
    begin
      Attr := S.Attr;                 { read the set into a local before 'in' }
      if faDirectory in Attr then
      begin
        WriteLn(Indent, S.Name, '/');
        Walk(Dir + '/' + S.Name, Depth + 1);
      end
      else
        WriteLn(Indent, S.Name, ' (', S.Size, ' bytes)');
    end;
  finally
    S.Free();
  end;
end;

var
  Root:     string;
  S:        TFileSearch;
  DirsOnly: TFileAttrs;
  Count:    Integer;
begin
  if ParamCount() >= 1 then
    Root := ParamStr(1)
  else
    Root := '.';

  { 1. Simple glob — every *.pas directly in Root, with flags + size. }
  WriteLn('=== *.pas in ', Root, ' ===');
  Count := 0;
  S := TFileSearch.Create(Root + '/*.pas');
  try
    while S.Next() do
    begin
      WriteLn('  ', AttrStr(S.Attr), '  ', S.Name, '  (', S.Size, ' bytes)');
      Count := Count + 1;
    end;
  finally
    S.Free();
  end;
  WriteLn('  ', Count, ' match(es)');

  { 2. Attribute filter — sub-directories only (empty filter = everything). }
  WriteLn('=== sub-directories of ', Root, ' ===');
  DirsOnly := [faDirectory];
  S := TFileSearch.Create(Root + '/*', DirsOnly);
  try
    while S.Next() do
      WriteLn('  ', S.Name, '/');
  finally
    S.Free();
  end;

  { 3. Recursive tree walk. }
  WriteLn('=== tree of ', Root, ' ===');
  Walk(Root, 0);
end.
