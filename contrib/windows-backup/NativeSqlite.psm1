#Requires -Version 5.1

if (-not ('SlackDump.Backup.NativeSqliteReader' -as [type])) {
    Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Runtime.InteropServices;
using System.Text;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace SlackDump.Backup
{
    public static class NativeSqliteReader
    {
        private const string Library = "winsqlite3.dll";
        private const int SQLITE_OPEN_READONLY = 0x00000001;
        private const int SQLITE_ROW = 100;
        private const int SQLITE_DONE = 101;

        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_open_v2(byte[] path, out IntPtr db, int flags, IntPtr vfs);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_close_v2(IntPtr db);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_prepare_v2(IntPtr db, IntPtr sql, int bytes, out IntPtr statement, out IntPtr tail);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_finalize(IntPtr statement);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_stmt_readonly(IntPtr statement);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_step(IntPtr statement);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern IntPtr sqlite3_errmsg(IntPtr db);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_column_count(IntPtr statement);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern IntPtr sqlite3_column_name(IntPtr statement, int column);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_column_type(IntPtr statement, int column);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern long sqlite3_column_int64(IntPtr statement, int column);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern double sqlite3_column_double(IntPtr statement, int column);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern IntPtr sqlite3_column_text(IntPtr statement, int column);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern IntPtr sqlite3_column_blob(IntPtr statement, int column);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_column_bytes(IntPtr statement, int column);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int Authorizer(IntPtr state, int action, IntPtr first, IntPtr second, IntPtr database, IntPtr source);
        [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_set_authorizer(IntPtr db, Authorizer callback, IntPtr state);

        private static readonly Authorizer ReadAuthorizer = Authorize;
        private static readonly HashSet<string> ReadPragmas = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "table_info", "table_xinfo", "table_list", "index_info", "index_xinfo", "index_list",
            "foreign_key_list", "foreign_key_check", "integrity_check", "quick_check", "database_list",
            "compile_options", "collation_list", "function_list", "module_list", "pragma_list"
        };
        private static readonly HashSet<string> GetterPragmas = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "schema_version", "user_version", "application_id", "data_version", "encoding",
            "page_count", "page_size", "freelist_count", "journal_mode"
        };

        private static int Authorize(IntPtr state, int action, IntPtr first, IntPtr second, IntPtr database, IntPtr source)
        {
            // SQLITE_READ, SQLITE_SELECT, SQLITE_FUNCTION, SQLITE_RECURSIVE.
            if (action == 20 || action == 21 || action == 31 || action == 33) return 0;
            // Some pragmas run during preparation; allow only known read operations.
            if (action == 19)
            {
                string name = Utf8String(first);
                if (ReadPragmas.Contains(name) || (second == IntPtr.Zero && GetterPragmas.Contains(name))) return 0;
            }
            return 1; // SQLITE_DENY also prevents ATTACH and transaction commands.
        }

        private static byte[] CopyBytes(IntPtr pointer, int length)
        {
            byte[] bytes = new byte[length];
            if (length != 0) Marshal.Copy(pointer, bytes, 0, length);
            return bytes;
        }

        private static string Utf8String(IntPtr pointer)
        {
            if (pointer == IntPtr.Zero) return String.Empty;
            int length = 0;
            while (Marshal.ReadByte(pointer, length) != 0) length++;
            return Encoding.UTF8.GetString(CopyBytes(pointer, length));
        }

        private static void Check(int result, IntPtr db, string operation)
        {
            if (result != 0)
                throw new InvalidOperationException("SQLite " + operation + " failed (" + result + "): " +
                    (db == IntPtr.Zero ? "No database handle." : Utf8String(sqlite3_errmsg(db))));
        }

        private static object Value(IntPtr statement, int column)
        {
            switch (sqlite3_column_type(statement, column))
            {
                case 1: return sqlite3_column_int64(statement, column);
                case 2: return sqlite3_column_double(statement, column);
                case 3:
                    IntPtr text = sqlite3_column_text(statement, column);
                    return Encoding.UTF8.GetString(CopyBytes(text, sqlite3_column_bytes(statement, column)));
                case 4:
                    IntPtr blob = sqlite3_column_blob(statement, column);
                    return CopyBytes(blob, sqlite3_column_bytes(statement, column));
                case 5: return null;
                default: throw new InvalidOperationException("Unknown SQLite value type.");
            }
        }

        // Public methods keep iterator interface calls compatible with PowerShell 5.1.
        public sealed class Cursor : IDisposable
        {
            private readonly IEnumerator<OrderedDictionary> rows;
            internal Cursor(IEnumerable<OrderedDictionary> source) { rows = source.GetEnumerator(); }
            public OrderedDictionary Current { get { return rows.Current; } }
            public bool MoveNext() { return rows.MoveNext(); }
            public void Dispose() { rows.Dispose(); }
        }

        public static Cursor Open(string path, string sql) { return new Cursor(Read(path, sql)); }

        private static IEnumerable<OrderedDictionary> Read(string path, string sql)
        {
            if (String.IsNullOrWhiteSpace(sql) || sql.IndexOf('\0') >= 0)
                throw new ArgumentException("SQL must be nonempty and must not contain NUL characters.", "sql");

            IntPtr db = IntPtr.Zero;
            IntPtr statement = IntPtr.Zero;
            IntPtr extra = IntPtr.Zero;
            GCHandle pinnedSql = default(GCHandle);
            try
            {
                Check(sqlite3_open_v2(Encoding.UTF8.GetBytes(path + "\0"), out db, SQLITE_OPEN_READONLY, IntPtr.Zero), db, "open");
                Check(sqlite3_set_authorizer(db, ReadAuthorizer, IntPtr.Zero), db, "set read-only authorizer");

                byte[] sqlBytes = Encoding.UTF8.GetBytes(sql + "\0");
                pinnedSql = GCHandle.Alloc(sqlBytes, GCHandleType.Pinned);
                IntPtr start = pinnedSql.AddrOfPinnedObject();
                IntPtr tail;
                Check(sqlite3_prepare_v2(db, start, sqlBytes.Length, out statement, out tail), db, "prepare");
                if (statement == IntPtr.Zero)
                    throw new ArgumentException("SQL must contain one read-only query.", "sql");
                if (sqlite3_stmt_readonly(statement) == 0)
                    throw new ArgumentException("Only read-only SQL is supported.", "sql");

                // Preparing the tail accepts trailing comments but rejects a second statement.
                int consumed = checked((int)(tail.ToInt64() - start.ToInt64()));
                IntPtr unused;
                Check(sqlite3_prepare_v2(db, tail, sqlBytes.Length - consumed, out extra, out unused), db, "prepare tail");
                if (extra != IntPtr.Zero)
                    throw new ArgumentException("Only one SQL statement is supported.", "sql");

                string[] names = new string[sqlite3_column_count(statement)];
                HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                for (int column = 0; column < names.Length; column++)
                {
                    names[column] = Utf8String(sqlite3_column_name(statement, column));
                    if (names[column].Length == 0 || !seen.Add(names[column]))
                        throw new ArgumentException("Result column names must be nonempty and unique (case-insensitive); use SQL aliases.", "sql");
                }

                int result;
                while ((result = sqlite3_step(statement)) == SQLITE_ROW)
                {
                    OrderedDictionary row = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                    for (int column = 0; column < names.Length; column++)
                        row.Add(names[column], Value(statement, column));
                    yield return row;
                }
                if (result != SQLITE_DONE) Check(result, db, "read");
            }
            finally
            {
                if (extra != IntPtr.Zero) sqlite3_finalize(extra);
                if (statement != IntPtr.Zero) sqlite3_finalize(statement);
                if (db != IntPtr.Zero) sqlite3_close_v2(db);
                if (pinnedSql.IsAllocated) pinnedSql.Free();
            }
        }
    }
}
'@
}

function Invoke-SbSqliteRead {
    <#
    .SYNOPSIS
    Reads one query from an existing SQLite file using the Windows SQLite library.
    .DESCRIPTION
    Emits one PSCustomObject per row, with Int64, Double, UTF-8 String, Byte[],
    or $null values. Empty results emit nothing. Supports SELECT/CTE queries
    and common read-only metadata/integrity pragmas. Use unique, nonempty
    column aliases. SQL batches and write operations are rejected.
    Native resources are released on completion, errors, and early pipeline exit.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $Path,

        [Parameter(Mandatory = $true, Position = 1)]
        [ValidateNotNullOrEmpty()]
        [string] $Sql
    )

    $ErrorActionPreference = 'Stop'
    $file = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($file.PSProvider.Name -ne 'FileSystem' -or $file.PSIsContainer) {
        throw 'Path must identify an existing SQLite file.'
    }

    $reader = [SlackDump.Backup.NativeSqliteReader]::Open($file.FullName, $Sql)
    try {
        while ($reader.MoveNext()) {
            [pscustomobject] $reader.Current
        }
    }
    finally {
        $reader.Dispose()
    }
}

Export-ModuleMember -Function Invoke-SbSqliteRead
