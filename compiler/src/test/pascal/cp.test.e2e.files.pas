{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.e2e.files;

{ E2E tests for the Files unit — TFileSearch directory iteration.  Each snippet
  builds its own fixture in a per-pid temp directory and asserts on entry
  counts, which are independent of the arbitrary order readdir() returns. }

interface

uses
  blaise.testing, classes, sysutils, cp.test.e2e.base;

type
  [Threaded]
  TE2EFilesTests = class(TE2ETestCase)
  protected
    procedure SetUp; override;
  published
    procedure TestRun_GlobFiltersByExtension;
    procedure TestRun_DirectoryFilterReturnsOnlyDirs;
    procedure TestRun_SkipsDotEntries;
  end;

implementation

const
  { Three .pas + one .txt in the fixture; '*.pas' must match exactly the two
    (alpha.pas, beta.pas) — gamma.txt is excluded by the glob. }
  SrcGlobExt =
    '''
        program P;
        uses Files;
        var S: TFileSearch; D: string; N: Integer;
        begin
          D := GetTempDir() + '/blaise_fs_ext_' + IntToStr(GetProcessID());
          ForceDirectories(D);
          WriteFile(D + '/alpha.pas', 'xx');
          WriteFile(D + '/beta.pas', '');
          WriteFile(D + '/gamma.txt', '');
          N := 0;
          S := TFileSearch.Create(D + '/*.pas');
          while S.Next() do
            N := N + 1;
          S.Free();
          WriteLn(N)
        end.
        ''';

  { Two files and one sub-directory; the [faDirectory] filter must yield only
    the directory. }
  SrcDirFilter =
    '''
        program P;
        uses Files;
        var S: TFileSearch; D, Nm: string; N: Integer;
        begin
          D := GetTempDir() + '/blaise_fs_dir_' + IntToStr(GetProcessID());
          ForceDirectories(D);
          WriteFile(D + '/one.txt', '');
          WriteFile(D + '/two.txt', '');
          ForceDirectories(D + '/subdir');
          N := 0;
          Nm := '';
          S := TFileSearch.Create(D + '/*', [faDirectory]);
          while S.Next() do
          begin
            N := N + 1;
            Nm := S.Name;
          end;
          S.Free();
          WriteLn(N);
          WriteLn(Nm)
        end.
        ''';

  { Fixture holds two files and one directory — three real entries.  A bare
    '*' search must return exactly those three: '.' and '..' are never
    surfaced. }
  SrcSkipsDots =
    '''
        program P;
        uses Files;
        var S: TFileSearch; D: string; N: Integer;
        begin
          D := GetTempDir() + '/blaise_fs_dot_' + IntToStr(GetProcessID());
          ForceDirectories(D);
          WriteFile(D + '/f1', '');
          WriteFile(D + '/f2', '');
          ForceDirectories(D + '/d1');
          N := 0;
          S := TFileSearch.Create(D + '/*');
          while S.Next() do
            N := N + 1;
          S.Free();
          WriteLn(N)
        end.
        ''';

procedure TE2EFilesTests.SetUp;
begin
  inherited SetUp();
  SetUpScratch('compiler/target/test-e2e-files');
end;

procedure TE2EFilesTests.TestRun_GlobFiltersByExtension;
var Output: string; RCode: Integer;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('compile+run', CompileAndRunWithRTL(SrcGlobExt, Output, RCode));
  AssertEquals('exit code 0', 0, RCode);
  AssertEquals('matched *.pas count', '2', Trim(Output));
end;

procedure TE2EFilesTests.TestRun_DirectoryFilterReturnsOnlyDirs;
var Output: string; RCode: Integer; Lines: TStringList;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('compile+run', CompileAndRunWithRTL(SrcDirFilter, Output, RCode));
  AssertEquals('exit code 0', 0, RCode);
  Lines := TStringList.Create();
  try
    Lines.Text := Trim(Output);
    AssertEquals('one directory matched', '1',      Lines.Strings[0]);
    AssertEquals('and it is subdir',      'subdir', Lines.Strings[1]);
  finally
    Lines.Free();
  end;
end;

procedure TE2EFilesTests.TestRun_SkipsDotEntries;
var Output: string; RCode: Integer;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('compile+run', CompileAndRunWithRTL(SrcSkipsDots, Output, RCode));
  AssertEquals('exit code 0', 0, RCode);
  AssertEquals('three real entries, no . or ..', '3', Trim(Output));
end;

end.
