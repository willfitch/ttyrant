@testable import DatabaseDriver
import Foundation
@testable import PostgresDriver
import os
import Testing
@testable import TTYrantUI

/// A PostgreSQL server of the tests' own: a new data directory in the
/// temporary folder, reached over a socket there, and over TLS on
/// 127.0.0.1 with a certificate made for the run. Started for the first test that needs it and stopped when
/// the tests exit. Nil where no PostgreSQL is installed; the tests are then
/// skipped. One that is installed and does not start fails the run (see
/// `aPostgresServerStarts`). `TTYRANT_TEST_POSTGRES_BIN` names the directory holding
/// `initdb` and `pg_ctl` when it is not one of the usual ones.
/// `TTYRANT_TEST_POSTGRES_LOG` names a file for the server's log, which else
/// goes with the server; it then has every connection too.
private final class TestServer: Sendable {
    /// The directory its programs are in; nil where it is not installed.
    static let bin: String? = {
        let named = ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_BIN"]
        let usual = ["18", "17", "16"].flatMap {
            ["/opt/homebrew/opt/postgresql@\($0)/bin", "/usr/local/opt/postgresql@\($0)/bin"]
        }
        let candidates = [named].compactMap { $0 } + usual + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0 + "/initdb") }
    }()
    static let started = Result { try bin.map(TestServer.init) }
    static var shared: TestServer? { (try? started.get()) ?? nil }

    /// Why a server that is installed did not start.
    struct StartFailure: Error, CustomStringConvertible {
        var description: String

        /// With the end of a log, where there is one.
        init(_ what: String, log: String? = nil) {
            let lines = log.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.split(separator: "\n").suffix(6) ?? []
            description = ([what] + lines.map(String.init)).joined(separator: "\n")
        }
    }

    let directory: String
    let port: String

    var settings: ConnectionSettings {
        ConnectionSettings(["host": directory, "port": port, "user": "tester", "dbname": "postgres"])
    }

    private init(bin: String) throws {
        // Short: a socket's path may not be much over a hundred characters.
        let directory = NSTemporaryDirectory() + "ttyrant-pg-\(getpid())"
        self.directory = directory
        var isStarted = false
        defer { if !isStarted { try? FileManager.default.removeItem(atPath: directory) } }
        try? FileManager.default.removeItem(atPath: directory)
        guard (try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)) != nil,
            Self.run(bin + "/initdb", ["-D", directory + "/data", "-U", "tester", "--auth=trust", "-E", "UTF8", "--no-sync"]),
            // macOS's own openssl, so the certificate owes nothing to the libpq under test.
            Self.run(
                "/usr/bin/openssl",
                [
                    "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost",
                    "-keyout", directory + "/data/server.key", "-out", directory + "/data/server.crt",
                ]),
            (try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: directory + "/data/server.key")) != nil
        else { throw StartFailure("Its data directory could not be made with \(bin)/initdb.") }

        let keptLog = ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_LOG"]
        let log = keptLog ?? directory + "/log"
        let logOptions = keptLog == nil ? "" : " -c log_connections=on -c log_disconnections=on"

        // Each connection's process keeps up to max_files_per_process files open, 1000 unless
        // told otherwise. With all the tests connected at once that is more than a CI machine
        // has for the whole system, and connections drop. 64 is the least the server takes.
        let options = "-c listen_addresses=127.0.0.1 -c ssl=on -c ssl_ca_file=server.crt -c fsync=off -c max_files_per_process=64"

        // Another process can take the port before the server does.
        var port = ""
        for _ in 0..<3 where !isStarted {
            port = String(try SSHTunnel.freePort())
            isStarted = Self.run(
                bin + "/pg_ctl",
                [
                    "-D", directory + "/data", "-l", log, "-w",
                    "-o", "\(options) -k \(directory) -p \(port)\(logOptions)", "start",
                ])
        }
        self.port = port
        guard isStarted else { throw StartFailure("\(bin)/pg_ctl did not start it.", log: log) }

        stopCommand = [bin + "/pg_ctl", "-D", directory + "/data", "-m", "immediate", "stop"]
        cleanupDirectory = directory
        atexit {
            if let command = stopCommand { _ = TestServer.run(command[0], Array(command.dropFirst())) }
            if let directory = cleanupDirectory { try? FileManager.default.removeItem(atPath: directory) }
        }
    }

    @discardableResult
    fileprivate static func run(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

/// For the exit handler, which can hold nothing itself.
nonisolated(unsafe) private var stopCommand: [String]?
nonisolated(unsafe) private var cleanupDirectory: String?

/// Takes the export wizard through its steps to the end; returns the file's text.
@MainActor
private func exported(
    _ export: TableExport, _ object: CatalogObject, format: ResultExport = .sql, rowsPerStatement: Int = 2,
    driver: any DatabaseDriver, connect: @escaping () async throws -> any DatabaseConnection
) async throws -> String {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = export.wizard(object, database: "db", connection: "Test", driver: driver, connect: connect)
    model.folder = folder
    model.format = format
    model.rowsPerStatementText = String(rowsPerStatement)
    while model.step != .progress {
        try #require(model.canGoNext)
        model.next()
    }
    while model.isRunning { try await Task.sleep(for: .milliseconds(5)) }
    guard case .finished(let url) = model.outcome else {
        throw DatabaseError(kind: .query, message: "The export did not finish: \(String(describing: model.outcome))")
    }
    return String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

/// A server that is installed and does not start fails the run, instead of
/// quietly skipping every test below. CI sets `TTYRANT_TEST_POSTGRES_REQUIRED`,
/// so there one that is not installed does too.
@Test(.enabled(
    if: TestServer.bin != nil || ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_REQUIRED"] != nil,
    "needs a PostgreSQL installation"))
func aPostgresServerStarts() throws {
    #expect(try TestServer.started.get() != nil, "TTYRANT_TEST_POSTGRES_REQUIRED is set, but PostgreSQL is not installed")
}

@Suite(.enabled(if: TestServer.shared != nil, "no PostgreSQL server: it is not installed, or aPostgresServerStarts says why"))
struct PostgresDriverTests {
    private let driver = PostgresDriver()

    private func connect() async throws -> any DatabaseConnection {
        try await driver.connect(try #require(TestServer.shared).settings)
    }

    @Test func connectsAndSaysWhereItIs() async throws {
        let port = try #require(TestServer.shared).port
        let connection = try await connect()
        #expect(connection.summary.hasPrefix("tester@local:\(port)/postgres, PostgreSQL "))
        await connection.close()
    }

    /// It goes to the tunnel's end on this Mac, and still checks the
    /// certificate for the name of the server beyond it.
    @Test func connectsThroughATunnelAndChecksTheServersOwnName() async throws {
        let server = try #require(TestServer.shared)
        var settings = server.settings
        settings["host"] = "localhost"
        settings["port"] = "6000"
        settings["sslmode"] = "verify-full"
        settings["sslrootcert"] = server.directory + "/data/server.crt"
        settings.setOn(.ssh, true)
        settings["ssh-host"] = "jump"
        // Never straight there when a tunnel was asked for.
        let error = await #expect(throws: DatabaseError.self) { try await driver.connect(settings) }
        #expect(error?.message == "The SSH tunnel is not open.")

        settings.tunnel = SSHTunnelLease(
            port: try #require(UInt16(server.port)), output: SSHOutput(),
            plan: try SSHTunnelPlan(settings, defaultPort: driver.defaultPort)) {}
        let connection = try await driver.connect(settings)
        #expect(connection.summary.hasPrefix("tester@localhost:6000/postgres, PostgreSQL "))
        await connection.close()

        settings["host"] = "db.invalid"
        let wrongName = await #expect(throws: DatabaseError.self) { try await driver.connect(settings) }
        #expect(wrongName?.message.contains("does not match host name \"db.invalid\"") == true)
        settings["sslmode"] = "require"
        settings["sslrootcert"] = nil
        await (try driver.connect(settings)).close()
    }

    @Test func aURLAloneIsEnough() async throws {
        let server = try #require(TestServer.shared)
        let host = try #require(server.directory.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let url = "postgresql://tester@\(host):\(server.port)/postgres"
        let connection = try await driver.connect(ConnectionSettings(["url": url]))
        #expect(try await connection.run("select 1", rowLimit: 10).first?.rows == [["1"]])
        await connection.close()
    }

    /// libpq links the OpenSSL in Vendor/openssl, not a copy of its own:
    /// this is the test that its TLS still works.
    @Test func connectsOverTLS() async throws {
        let server = try #require(TestServer.shared)
        let url = "postgresql://tester@127.0.0.1:\(server.port)/postgres?sslmode=require"
        let connection = try await driver.connect(ConnectionSettings(["url": url]))
        let row = try await connection.run(
            "select ssl, version from pg_catalog.pg_stat_ssl where pid = pg_catalog.pg_backend_pid()", rowLimit: 1
        ).first?.rows.first
        #expect(row?.first == "t")
        #expect(row?.last??.hasPrefix("TLSv1.") == true)
        await connection.close()
    }

    /// The SSL page's fields. The server's certificate, self-signed, is its
    /// own authority, and stands in for a client's too.
    @Test func theSSLFieldsCountOnlyWithAModeThatUsesSSL() async throws {
        let server = try #require(TestServer.shared)
        let certificate = server.directory + "/data/server.crt"
        func session(_ ssl: [String: String], host: String = "localhost") async throws -> [String?] {
            var settings = server.settings
            settings["host"] = host
            settings.values.merge(ssl) { $1 }
            let connection = try await driver.connect(settings)
            let row = try await connection.run(
                "select ssl, client_dn from pg_catalog.pg_stat_ssl where pid = pg_catalog.pg_backend_pid()", rowLimit: 1
            ).first?.rows.first
            await connection.close()
            return try #require(row)
        }
        let full = ["sslmode": "verify-full", "sslrootcert": certificate]
        #expect(try await session(full).first == "t")
        // The certificate is for localhost, and says nothing of this address.
        await #expect(throws: DatabaseError.self) { try await session(full, host: "127.0.0.1") }
        #expect(try await session(full.merging(["sslmode": "verify-ca"]) { $1 }, host: "127.0.0.1").first == "t")

        let missing = ["sslrootcert": "/nonexistent/ca.crt"]
        await #expect(throws: DatabaseError.self) { try await session(missing.merging(["sslmode": "verify-full"]) { $1 }) }
        #expect(try await session(missing).first == "t")
        #expect(try await session(missing.merging(["sslmode": "disable"]) { $1 }).first == "f")

        let client = ["sslmode": "require", "sslcert": certificate, "sslkey": server.directory + "/data/server.key"]
        #expect(try await session(client) == ["t", "/CN=localhost"])
    }

    @Test func aServerThatIsNotThereIsAConnectionError() async throws {
        let server = try #require(TestServer.shared)
        var settings = server.settings
        settings["port"] = "1"
        let error = await #expect(throws: DatabaseError.self) { try await driver.connect(settings) }
        #expect(error?.kind == .connection)
        #expect(error?.message.isEmpty == false)
    }

    @Test func valuesComeAsTheTextPsqlPrintsWithTheirTypeNames() async throws {
        let connection = try await connect()
        let sql = """
            select 7 as n, 'héllo'::text as t, null::text as nothing, date '2026-12-19' as d,
                   1.50::numeric(10,2) as price, '{1,2}'::int[] as list, '{"a": 1}'::jsonb as doc, true as yes
            """
        let result = try #require(try await connection.run(sql, rowLimit: 10).first)
        #expect(result.rows == [["7", "héllo", nil, "2026-12-19", "1.50", "{1,2}", "{\"a\": 1}", "t"]])
        #expect(result.columns.map(\.name) == ["n", "t", "nothing", "d", "price", "list", "doc", "yes"])
        // The array's type is not one of the common ones: the server was asked for its name.
        #expect(
            result.columns.map(\.typeName)
                == ["integer", "text", "text", "date", "numeric", "integer[]", "jsonb", "boolean"])
        #expect(result.status == "SELECT 1")
        await connection.close()
    }

    @Test func eachStatementGivesItsOwnResult() async throws {
        let connection = try await connect()
        let results = try await connection.run(
            "create temp table t (x int); insert into t values (1), (2); select x from t order by x", rowLimit: 10)
        #expect(results.map(\.status) == ["CREATE TABLE", "INSERT 0 2", "SELECT 2"])
        #expect(results[1].rowsAffected == 2)
        #expect(results[1].columns.isEmpty)
        #expect(results[2].rows == [["1"], ["2"]])
        await connection.close()
    }

    @Test func anErrorPointsIntoTheWholeTextAndKeepsWhatRanBefore() async throws {
        let connection = try await connect()
        let sql = "select 1;\nselect * from no_such_table"
        let error = await #expect(throws: DatabaseError.self) { try await connection.run(sql, rowLimit: 10) }
        #expect(error?.kind == .query)
        #expect(error?.code == "42P01")
        #expect(error?.message == "relation \"no_such_table\" does not exist")
        // Counted from 1, in characters of everything that was sent.
        #expect(error?.position == 25)
        #expect(error?.resultsBefore.map(\.rows) == [[["1"]]])
        // The connection is still good.
        #expect(try await connection.run("select 2", rowLimit: 10).first?.rows == [["2"]])
        await connection.close()
    }

    private static let big = "select generate_series(1, 100000000)"

    private func count(_ table: String, on connection: any DatabaseConnection) async throws -> String? {
        try await connection.run("select count(*) from \(table)", rowLimit: 1).first?.rows.first?.first ?? nil
    }

    @Test func aScriptKeepsItsWritesAndGoesOnPastTheLimit() async throws {
        let connection = try await connect()
        _ = try await connection.run("create table limit_script (x int)", rowLimit: 1)
        let started = ContinuousClock.now
        let results = try await connection.run(
            "insert into limit_script values (1); \(Self.big); insert into limit_script values (2); select 'last' -- done",
            rowLimit: 1000)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(results.map(\.isCutShort) == [false, true, false, false])
        #expect(results[1].rows.count == 1000)
        #expect(results[3].rows == [["last"]])
        #expect(await connection.isInTransaction() == false)
        // Committed: another connection sees both.
        let other = try await connect()
        #expect(try await count("limit_script", on: other) == "2")
        await other.close()
        _ = try await connection.run("drop table limit_script", rowLimit: 1)
        await connection.close()
    }

    @Test func anOpenTransactionOutlivesAQueryPastTheLimit() async throws {
        let connection = try await connect()
        _ = try await connection.run("create table limit_open (x int)", rowLimit: 1)
        _ = try await connection.run("begin", rowLimit: 1000)
        _ = try await connection.run("insert into limit_open values (1)", rowLimit: 1000)
        #expect(try await connection.run(Self.big, rowLimit: 1000).first?.isCutShort == true)
        // One row over: the stop can come after the server is done.
        for _ in 0..<5 {
            #expect(try await connection.run("select generate_series(1, 1001)", rowLimit: 1000).first?.isCutShort == true)
        }
        #expect(await connection.isInTransaction())
        #expect(try await count("limit_open", on: connection) == "1")
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await count("limit_open", on: connection) == "0")

        // A script's own `begin` leaves the transaction open, as it always did.
        _ = try await connection.run("begin; insert into limit_open values (1); \(Self.big)", rowLimit: 1000)
        #expect(await connection.isInTransaction())
        _ = try await connection.run("commit; drop table limit_open", rowLimit: 1)
        await connection.close()
    }

    @Test func aWriteThatReturnsRowsPastTheLimitIsKept() async throws {
        let connection = try await connect()
        _ = try await connection.run("create table limit_returning (x int)", rowLimit: 1)
        let insert = "insert into limit_returning select generate_series(1, 50000) returning x"
        let alone = try await connection.run(insert, rowLimit: 1000)
        #expect(alone.first?.rows.count == 1000)
        #expect(alone.first?.isCutShort == true)
        _ = try await connection.run("with w as (\(insert)) select x from w; select 1", rowLimit: 1000)
        #expect(try await count("limit_returning", on: connection) == "100000")
        _ = try await connection.run("drop table limit_returning", rowLimit: 1)
        await connection.close()
    }

    @Test func aScriptThatFailsIsStillAllOrNothing() async throws {
        let connection = try await connect()
        _ = try await connection.run("create table limit_failing (x int)", rowLimit: 1)
        let sql = "insert into limit_failing values (1); select nope"
        let error = await #expect(throws: DatabaseError.self) { try await connection.run(sql, rowLimit: 10) }
        #expect(error?.position == 46)
        #expect(error?.resultsBefore.map(\.status) == ["INSERT 0 1"])
        #expect(error?.rolledBackBefore == true)
        #expect(await connection.isInTransaction() == false)
        #expect(try await count("limit_failing", on: connection) == "0")

        // What the script committed itself stays.
        let committed = "begin; insert into limit_failing values (1); commit; select nope"
        let later = await #expect(throws: DatabaseError.self) { try await connection.run(committed, rowLimit: 10) }
        #expect(later?.rolledBackBefore == false)
        #expect(try await count("limit_failing", on: connection) == "1")

        let running = Task { try await connection.run("insert into limit_failing values (2); select pg_sleep(30)", rowLimit: 10) }
        try await Task.sleep(for: .milliseconds(300))
        connection.cancel()
        let canceled = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(canceled?.kind == .canceled)
        #expect(try await count("limit_failing", on: connection) == "1")
        _ = try await connection.run("drop table limit_failing", rowLimit: 1)
        await connection.close()
    }

    @Test func aRoutineWithoutQuotesRunsWholeInAScript() async throws {
        let connection = try await connect()
        let results = try await connection.run(
            """
            create function pg_temp.limit_body(x int) returns int begin atomic
              select 1; select case when x > 0 then 1 else 2 end;
            end;
            select pg_temp.limit_body(5)
            """, rowLimit: 10)
        #expect(results.count == 2)
        #expect(results.last?.rows == [["1"]])
        await connection.close()
    }

    @Test func aResultPastTheLimitIsCutShortAndTheQueryStopped() async throws {
        let connection = try await connect()
        let started = ContinuousClock.now
        // Left to finish, this would send a hundred million rows.
        let results = try await connection.run("select generate_series(1, 100000000)", rowLimit: 1000)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(results.count == 1)
        #expect(results[0].rows.count == 1000)
        #expect(results[0].rows.last == ["1000"])
        #expect(results[0].isCutShort)

        let small = try await connection.run("select generate_series(1, 3)", rowLimit: 1000)
        #expect(small[0].rows.count == 3)
        #expect(!small[0].isCutShort)
        await connection.close()
    }

    @Test func everyMaintenanceStatementRunsAndSaysWhatItDid() async throws {
        let connection = try await freshDatabase("maintained")
        _ = try await connection.run(
            #"create table "Order Lines" (id int primary key); insert into "Order Lines" select generate_series(1, 100)"#,
            rowLimit: 1)
        #expect(driver.capabilities.maintenance.count == 8)
        for maintenance in driver.capabilities.maintenance {
            let messages = OSAllocatedUnfairLock(initialState: [ServerMessage]())
            try await connection.maintain(maintenance.sql(#"public."Order Lines""#)) { message in
                messages.withLock { $0.append(message) }
            }
            let said = messages.withLock { $0 }
            #expect(!said.isEmpty && said.allSatisfy { $0.level == .info }, "\(maintenance.statement)")
            #expect(said.contains { $0.text.hasPrefix("INFO: ") && $0.text.contains("Order Lines") }, "\(maintenance.statement)")
        }
        await connection.close()
    }

    /// A table the user may not vacuum or analyze is skipped and the statement
    /// succeeds; one the user may not reindex is an error.
    @Test func maintenanceTheUserMayNotDoIsDenied() async throws {
        let connection = try await freshDatabase("maintained_denied")
        _ = try await connection.run(
            """
            create table kept (id int primary key);
            drop role if exists maintains_denied; create role maintains_denied; set role maintains_denied
            """, rowLimit: 1)
        for maintenance in driver.capabilities.maintenance {
            let messages = OSAllocatedUnfairLock(initialState: [ServerMessage]())
            let run = { try await connection.maintain(maintenance.sql("kept")) { message in messages.withLock { $0.append(message) } } }
            if maintenance.name == "Reindex" {
                let refused = await #expect(throws: DatabaseError.self) { try await run() }
                #expect(refused?.kind == .query && refused?.message.contains("kept") == true)
                continue
            }
            try await run()
            let said = messages.withLock { $0 }
            #expect(said.map(\.level) == [.denied], "\(maintenance.statement)")
            #expect(said.first?.text.contains("kept") == true, "\(maintenance.statement)")
        }
        _ = try await connection.run("reset role; drop role maintains_denied", rowLimit: 1)
        await connection.close()
    }

    /// Some partitions done and one skipped: both are said. Any other warning is only that.
    @Test func maintenanceTellsADeniedPartitionFromOtherWarnings() async throws {
        let connection = try await freshDatabase("maintained_partly")
        _ = try await connection.run(
            """
            drop role if exists maintains_partly; create role maintains_partly;
            create table parted (id int) partition by range (id);
            create table mine partition of parted for values from (0) to (10);
            create table theirs partition of parted for values from (10) to (20);
            alter table parted owner to maintains_partly; alter table mine owner to maintains_partly;
            set role maintains_partly
            """, rowLimit: 1)
        let messages = OSAllocatedUnfairLock(initialState: [ServerMessage]())
        try await connection.maintain("VACUUM (VERBOSE) parted") { message in messages.withLock { $0.append(message) } }
        let said = messages.withLock { $0 }
        #expect(said.contains { $0.level == .info && $0.text.contains("mine") })
        #expect(said.filter { $0.level != .info }.map(\.level) == [.denied])
        #expect(said.contains { $0.level == .denied && $0.text.contains("theirs") })

        messages.withLock { $0 = [] }
        try await connection.maintain("do $$ begin raise warning 'permission denied to vacuum'; end $$") { message in
            messages.withLock { $0.append(message) }
        }
        #expect(messages.withLock { $0 }.map(\.level) == [.warning])
        _ = try await connection.run("reset role; drop owned by maintains_partly; drop role maintains_partly", rowLimit: 1)
        await connection.close()
    }

    @Test func maintenanceHandsOverErrorsAndCanBeStopped() async throws {
        let connection = try await freshDatabase("maintained_not")
        _ = try await connection.run("create table kept (id int)", rowLimit: 1)
        let refused = await #expect(throws: DatabaseError.self) { try await connection.maintain("VACUUM (VERBOSE) gone") { _ in } }
        #expect(refused?.message.contains("gone") == true)

        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = "maintained_not"
        let blocker = try await driver.connect(settings)
        _ = try await blocker.run("begin; lock table kept in access exclusive mode", rowLimit: 1)
        let running = Task { try await connection.maintain("VACUUM (FULL, VERBOSE) kept") { _ in } }
        try await Task.sleep(for: .milliseconds(300))
        connection.cancel()
        let stopped = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(stopped?.kind == .canceled)
        await blocker.close()
        await connection.close()
    }

    @Test func aRunningQueryCanBeStopped() async throws {
        let connection = try await connect()
        let started = ContinuousClock.now
        let running = Task { try await connection.run("select pg_sleep(30)", rowLimit: 10) }
        try await Task.sleep(for: .milliseconds(300))
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(error?.kind == .canceled)
        #expect(ContinuousClock.now - started < .seconds(10))
        // Stopping when nothing runs does nothing, and the connection is still good.
        connection.cancel()
        #expect(try await connection.run("select 3", rowLimit: 10).first?.rows == [["3"]])
        await connection.close()
    }

    @Test func aClosedConnectionRefusesToRun() async throws {
        let connection = try await connect()
        await connection.close()
        let error = await #expect(throws: DatabaseError.self) { try await connection.run("select 1", rowLimit: 1) }
        #expect(error?.kind == .connection)
    }

    @Test func theCatalogIsATreeOfSchemasTablesAndColumns() async throws {
        let connection = try await connect()
        _ = try await connection.run(
            """
            create schema if not exists shop;
            create table if not exists shop.orders (id bigint primary key, placed timestamptz, note varchar(40));
            create or replace view shop.recent as select id from shop.orders
            """, rowLimit: 1)
        let catalog = try await connection.catalog()
        let shop = try #require(catalog.first { $0.name == "shop" })
        #expect(shop.kind == "schema")
        #expect(shop.children.map(\.name) == ["orders", "recent"])
        #expect(shop.children.map(\.kind) == ["table", "view"])
        #expect(
            shop.children[0].children == [
                CatalogNode(name: "id", kind: "column", detail: "bigint"),
                CatalogNode(name: "placed", kind: "column", detail: "timestamp with time zone"),
                CatalogNode(name: "note", kind: "column", detail: "character varying(40)"),
            ])
        // The server's own schemas are read too, and known for what they are.
        #expect(catalog.contains { $0.name == "pg_catalog" })
        #expect(PostgresDriver().isSystemSchema("pg_catalog"))
        #expect(PostgresDriver().isSystemSchema("information_schema"))
        #expect(!PostgresDriver().isSystemSchema("shop"))
        await connection.close()
    }

    /// The schema names land in follows the search path, and is not asked
    /// in a failed transaction.
    @Test func itSaysWhichSchemaItIsIn() async throws {
        let connection = try await connect()
        #expect(await connection.currentSchema() == "public")
        _ = try await connection.run("create schema if not exists sales; set search_path = sales, public", rowLimit: 1)
        #expect(await connection.currentSchema() == "sales")
        _ = try await connection.run("begin", rowLimit: 1)
        _ = try? await connection.run("select nope", rowLimit: 1)
        #expect(await connection.currentSchema() == nil)
        _ = try await connection.run("rollback; drop schema sales", rowLimit: 1)
        await connection.close()
    }

    /// The chosen schema goes in front of the path, in place of the one
    /// chosen before, and closing loses nothing by it.
    @Test func aChosenSchemaGoesInFrontOfThePath() async throws {
        let connection = try await connect()
        func path() async throws -> String? {
            try await connection.run("show search_path", rowLimit: 1).first?.rows.first?.first ?? nil
        }
        _ = try await connection.run(
            """
            create schema "Chosen, 'One'"; create schema chosen_two;
            create table "Chosen, 'One'".here (x int); create table public.chosen_fallback (x int)
            """, rowLimit: 1)
        #expect(try await connection.schemas().contains("Chosen, 'One'"))
        #expect(try await !connection.schemas().contains("pg_toast"))
        try await connection.setSchema("chosen_two")
        try await connection.setSchema("Chosen, 'One'")
        #expect(try await path() == "\"Chosen, 'One'\", \"$user\", public")
        #expect(await connection.currentSchema() == "Chosen, 'One'")
        _ = try await connection.run("select * from here, chosen_fallback", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == nil)

        // The user's own path is a reason, and the one the next goes in front of.
        _ = try await connection.run("set search_path = public", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "has settings made with SET")
        try await connection.setSchema("chosen_two")
        #expect(try await path() == "chosen_two, public")

        // Rolled back, the path is what it was.
        _ = try await connection.run("begin", rowLimit: 1)
        try await connection.setSchema("Chosen, 'One'")
        #expect(await connection.currentSchema() == "Chosen, 'One'")
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(await connection.currentSchema() == "chosen_two")
        #expect(await connection.reasonToStayOpen() == nil)

        await #expect(throws: DatabaseError.self) { try await connection.setSchema("chosen_nowhere") }
        #expect(await connection.currentSchema() == "chosen_two")
        _ = try await connection.run(
            "drop schema \"Chosen, 'One'\" cascade; drop schema chosen_two; drop table public.chosen_fallback", rowLimit: 1)
        await connection.close()
    }

    /// What a new connection would not have: an open transaction, `SET`
    /// values, temporary tables. What the connection itself set does not count.
    @Test func itSaysWhatClosingWouldLose() async throws {
        let connection = try await connect()
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(await !connection.isInTransaction())
        _ = try await connection.run("begin", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        #expect(await connection.isInTransaction())
        _ = try? await connection.run("select nope", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        #expect(await connection.isInTransaction())
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(await !connection.isInTransaction())
        _ = try await connection.run("set search_path = public", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "has settings made with SET")
        _ = try await connection.run("create temp table scratch (x int)", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "holds temporary tables")
        await connection.close()
        #expect(await connection.reasonToStayOpen() == nil)
    }

    @Test func anEmptySchemaStillShows() async throws {
        let connection = try await connect()
        _ = try await connection.run("create schema if not exists bare", rowLimit: 1)
        let catalog = try await connection.catalog()
        #expect(catalog.first { $0.name == "bare" } == CatalogNode(name: "bare", kind: "schema"))
        await connection.close()
    }

    @Test func itListsTheServersDatabasesAndSaysWhichItIsOn() async throws {
        let connection = try await connect()
        let current = try #require(connection.database)
        let databases = try await connection.databases()
        #expect(databases.contains(current))
        #expect(databases.contains("postgres"))
        // Templates cannot be browsed into.
        #expect(!databases.contains("template0") && !databases.contains("template1"))
        #expect(databases == databases.sorted())
        await connection.close()
    }

    @Test func theCatalogMarksWhatAnExtensionBrought() async throws {
        let connection = try await freshDatabase("extension_functions")
        _ = try await connection.run(
            """
            create schema identity;
            create extension pgcrypto schema identity;
            create function identity.hashed(word text) returns text language sql
              as $$ select identity.crypt(word, identity.gen_salt('bf')) $$;
            """, rowLimit: 1)
        let nodes = try #require(try await connection.catalog().first { $0.name == "identity" }).children
        #expect(nodes.filter { !$0.isFromExtension }.map(\.name) == ["hashed"])
        let crypt = try #require(nodes.first { $0.name == "crypt" })
        #expect(crypt.isFromExtension)
        // Still there for completion and the parameter hint.
        #expect(crypt.parameters?.map(\.type) == ["text", "text"])
        await connection.close()
    }

    /// In a database of its own: another test reading the catalog as the enum
    /// goes would fail on the default that is a value of it.
    @Test func theCatalogSaysWhatACallTakes() async throws {
        let connection = try await freshDatabase("call_parameters")
        _ = try await connection.run(
            """
            create schema calls;
            create type calls.mood as enum ('ok');
            create function calls.users(customer uuid, "limit" integer default 50, note text default 'a, b',
                feeling calls.mood default 'ok', since date default null, at timestamptz default now(),
                mixed text default 'a'::text || 'b',
                out total bigint, out name text)
              language sql as 'select 1::bigint, null::text';
            create function calls.many(text, variadic parts text[]) returns text language sql as 'select $1';
            create function calls.listed(a int) returns table (b int) language sql as 'select 1';
            create function calls.nothing() returns int language sql as 'select 1';
            create procedure calls.tidy(days int, inout kept int, out gone int) language sql as 'select 1, 2';
            """, rowLimit: 1)
        let catalog = try await connection.catalog()
        await connection.close()
        let routines = try #require(catalog.first { $0.name == "calls" }).children
        func parameters(_ name: String) -> [RoutineParameter]? { routines.first { $0.name == name }?.parameters }
        // What comes back is not passed.
        #expect(parameters("users") == [
            .init(name: "customer", type: "uuid"),
            .init(name: "limit", type: "integer", defaultValue: "50"),
            .init(name: "note", type: "text", defaultValue: "'a, b'"),
            .init(name: "feeling", type: "calls.mood", defaultValue: "'ok'"),
            .init(name: "since", type: "date", defaultValue: "NULL"),
            .init(name: "at", type: "timestamp with time zone", defaultValue: "now()"),
            // Only a constant loses the cast the server writes after it.
            .init(name: "mixed", type: "text", defaultValue: "('a'::text || 'b'::text)"),
        ])
        #expect(parameters("many") == [.init(name: nil, type: "text"), .init(name: "parts", type: "text[]", isVariadic: true)])
        #expect(parameters("listed") == [.init(name: "a", type: "integer")])
        #expect(parameters("nothing") == [])
        #expect(parameters("tidy") == [
            .init(name: "days", type: "integer"), .init(name: "kept", type: "integer", mode: "INOUT"),
            .init(name: "gone", type: "integer", mode: "OUT"),
        ])
    }

    /// An enum's value taken from under a function's default leaves what a
    /// drop during the read does, for good: said, not tried forever.
    @Test func aCatalogErrorThatStaysIsReported() async throws {
        let connection = try await freshDatabase("catalog_broken")
        _ = try await connection.run(
            """
            create type mood as enum ('ok');
            create function f(a mood default 'ok') returns int language sql as 'select 1';
            set allow_system_table_mods = on;
            delete from pg_catalog.pg_enum where enumtypid = 'mood'::regtype
            """, rowLimit: 1)
        let error = await #expect(throws: DatabaseError.self) { try await connection.catalog() }
        #expect(error?.code == "22P03")
        // The connection is none the worse for it.
        #expect(try await connection.run("drop function f; select 1", rowLimit: 1).last?.rows == [["1"]])
        #expect(try await connection.catalog().contains { $0.name == "public" })
        await connection.close()
    }

    @Test func theServerHasEveryFunctionOffered() async throws {
        let connection = try await connect()
        let has = try await connection.run("select distinct proname from pg_proc where pronamespace = 'pg_catalog'::regnamespace", rowLimit: .max)
        await connection.close()
        let known = Set(has[0].rows.compactMap { $0[0] })
        // The grammar's own.
        let syntax: Set = ["cast", "coalesce", "greatest", "grouping", "least", "nullif", "trim"]
        #expect(driver.dialect.functions.subtracting(known).subtracting(syntax).sorted() == [])
    }

    @Test func theDialectSaysWhatIsParticularToPostgres() {
        let dialect = driver.dialect
        #expect(dialect.hasDollarQuotedStrings)
        #expect(dialect.blockCommentsNest)
        #expect(dialect.keywords.isSuperset(of: ["select", "returning", "ilike"]))
        #expect(dialect.keywords.allSatisfy { $0 == $0.lowercased() && !$0.isEmpty })
    }

    @Test func fetchesInBatchesThroughACursorAndStopsAtTheLimit() async throws {
        let connection = try await connect()
        let batches = Batches()
        try await connection.fetch("select g as n from generate_series(1, 1203) g", batchSize: 500, limit: nil) { columns, rows in
            await batches.add(columns.map(\.name), rows)
            return true
        }
        #expect(await batches.sizes == [500, 500, 203])
        #expect(await batches.names == ["n"])
        #expect(await batches.rows.last == ["1203"])

        let limited = Batches()
        try await connection.fetch("select g from generate_series(1, 1203) g", batchSize: 500, limit: 700) { columns, rows in
            await limited.add(columns.map(\.name), rows)
            return true
        }
        #expect(await limited.sizes == [500, 200])
        // The transaction is over, and the connection still works.
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(try await connection.run("select 2", rowLimit: 10).first?.rows == [["2"]])
        await connection.close()
    }

    @Test func fetchingWritesNothing() async throws {
        let connection = try await connect()
        _ = try await connection.run("create temporary table kept (n int)", rowLimit: 0)
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.fetch("insert into kept values (1) returning n", batchSize: 500, limit: nil) { _, _ in true }
        }
        #expect(error?.kind == .query)
        #expect(try await connection.run("select count(*) from kept", rowLimit: 10).first?.rows == [["0"]])
        await connection.close()
    }

    // MARK: Descriptions and DDL

    /// A database of a test's own, dropped and made again.
    private func freshDatabase(_ name: String) async throws -> any DatabaseConnection {
        let connection = try await connect()
        _ = try await connection.run("drop database if exists \(name) with (force)", rowLimit: 1)
        _ = try await connection.run("create database \(name)", rowLimit: 1)
        await connection.close()
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = name
        return try await driver.connect(settings)
    }

    /// Runs an object's DDL in an empty database holding only what `needs`
    /// makes, and expects the same object there. Returns the DDL.
    @discardableResult
    private func expectSame(
        _ object: CatalogObject, on original: any DatabaseConnection, in name: String, needs: String
    ) async throws -> String {
        let ddl = try await original.ddl(for: object)
        let copy = try await freshDatabase(name)
        _ = try await copy.run(needs, rowLimit: 1)
        do {
            _ = try await copy.run(ddl, rowLimit: 1)
        } catch {
            Issue.record("\(error)\n\(ddl)")
        }
        #expect(try await copy.ddl(for: object) == ddl)
        if !object.kind.isRoutine {
            #expect(try await copy.describe(object) == original.describe(object))
        }
        await copy.close()
        return ddl
    }

    private static let shopNeeds = """
        create schema shop; create schema "Odd Place";
        create type "Odd Place"."Mood" as enum ('ok', 'it''s bad');
        create table shop.customers (region int, id int, primary key (region, id));
        """

    private static let shopTable = #"""
        create function shop.touch() returns trigger language plpgsql as $$ begin new.note := 'a;b'; return new; end $$;
        create unlogged table shop."Order Lines" (
          id bigint generated always as identity (start with 100 increment by 5),
          serial_no smallserial,
          "select" text collate "C" default 'it''s \ odd' not null,
          mood "Odd Place"."Mood" default 'it''s bad',
          region int, customer int,
          price numeric(10,2) constraint price_given not null check (price > 0),
          total numeric generated always as (price * 2) stored,
          during tstzrange, note varchar(40), parent bigint,
          primary key (id) include (price),
          constraint "Unique One" unique nulls not distinct (note, region) deferrable initially deferred,
          constraint to_customer foreign key (region, customer) references shop.customers on delete cascade on update set null,
          constraint to_self foreign key (parent) references shop."Order Lines",
          constraint no_overlap exclude using gist (during with &&)
        ) with (fillfactor = 70);
        alter table shop."Order Lines" drop column parent cascade;
        alter table shop."Order Lines" add column later int default 7;
        alter table shop."Order Lines" add constraint unchecked check (later < 1000) not valid;
        create unique index by_mood on shop."Order Lines" (lower(note), price desc) include (region) where price > 5;
        create index on shop."Order Lines" using hash (region);
        create trigger "Touch It" before insert or update of note on shop."Order Lines"
          for each row when (new.note is not null) execute function shop.touch('x');
        create trigger touch_again before delete on shop."Order Lines" for each row execute function shop.touch();
        alter table shop."Order Lines" disable trigger touch_again;
        comment on table shop."Order Lines" is 'What''s in an order \ a line';
        comment on column shop."Order Lines"."select" is 'odd name';
        comment on index shop.by_mood is 'an index';
        comment on constraint to_customer on shop."Order Lines" is 'a key';
        comment on trigger "Touch It" on shop."Order Lines" is 'a trigger'
        """#

    @Test func aTableIsDescribedInFull() async throws {
        let connection = try await freshDatabase("described")
        _ = try await connection.run(Self.shopNeeds + Self.shopTable, rowLimit: 1)
        let table = try await connection.describe(CatalogObject(kind: .table, schema: "shop", name: "Order Lines"))

        #expect(
            table.columns.map(\.name)
                == ["id", "serial_no", "select", "mood", "region", "customer", "price", "total", "during", "note", "later"])
        let columns = Dictionary(uniqueKeysWithValues: table.columns.map { ($0.name, $0) })
        #expect(columns["id"] == .init(name: "id", type: "bigint", isNullable: false, generation: .identity(always: true)))
        #expect(columns["serial_no"]?.defaultValue == "nextval('shop.\"Order Lines_serial_no_seq\"'::regclass)")
        #expect(
            columns["select"]
                == .init(
                    name: "select", type: "text", isNullable: false, defaultValue: #"'it''s \ odd'::text"#,
                    collation: "pg_catalog.\"C\"", comment: "odd name"))
        #expect(columns["mood"]?.type == "\"Odd Place\".\"Mood\"")
        #expect(columns["price"]?.isNullable == false)
        #expect(columns["price"]?.type == "numeric(10,2)")
        guard case .expression(let total, isStored: true)? = columns["total"]?.generation else {
            Issue.record("total is not generated")
            return
        }
        #expect(total.contains("price"))
        #expect(columns["total"]?.defaultValue == nil)
        #expect(columns["later"]?.defaultValue == "7")

        #expect(table.primaryKey?.columns == ["id"])
        #expect(table.primaryKey?.definition == "PRIMARY KEY (id) INCLUDE (price)")
        #expect(table.uniqueConstraints.map(\.name) == ["Unique One"])
        #expect(table.uniqueConstraints.first?.columns == ["note", "region"])
        #expect(table.checks.map(\.name) == ["Order Lines_price_check", "unchecked"])
        #expect(table.checks.last?.expression == "(later < 1000)")
        #expect(table.foreignKeys.count == 1)
        let key = try #require(table.foreignKeys.first)
        #expect(key.name == "to_customer")
        #expect(key.columns == ["region", "customer"])
        #expect(key.referencedSchema == "shop" && key.referencedTable == "customers")
        #expect(key.referencedColumns == ["region", "id"])
        #expect(key.onDelete == "CASCADE" && key.onUpdate == "SET NULL")

        let indexes = Dictionary(uniqueKeysWithValues: table.indexes.map { ($0.name, $0) })
        #expect(indexes.count == 5)
        let byMood = try #require(indexes["by_mood"])
        #expect(byMood.parts == [.init(.expression("lower((note)::text)")), .init(.column("price"), isDescending: true)])
        #expect(byMood.includedColumns == ["region"])
        #expect(byMood.isUnique && byMood.method == "btree" && byMood.constraint == nil)
        #expect(byMood.predicate == "(price > (5)::numeric)")
        #expect(byMood.comment == "an index")
        #expect(indexes["Order Lines_region_idx"]?.method == "hash")
        #expect(indexes["Unique One"]?.constraint == "Unique One")
        #expect(indexes["no_overlap"]?.constraint == "no_overlap")

        #expect(table.triggers.map(\.name) == ["Touch It", "touch_again"])
        #expect(table.triggers.map(\.isEnabled) == [true, false])
        #expect(table.triggers[0].definition.hasPrefix("CREATE TRIGGER \"Touch It\" BEFORE INSERT OR UPDATE OF note"))
        let function = try #require(table.triggers[0].function)
        #expect(function == CatalogObject(kind: .function, schema: "shop", name: "touch", signature: ""))
        #expect(try await connection.ddl(for: function).contains("new.note := 'a;b'"))
        #expect(table.comment == #"What's in an order \ a line"#)
        #expect(table.options == [.init(id: "tablespace", label: "Tablespace", value: "pg_default")])
        await connection.close()
    }

    /// The definition runs on an empty database and gives the table back.
    @Test func aTablesDDLMakesItAgain() async throws {
        let connection = try await freshDatabase("ddl_table")
        _ = try await connection.run(Self.shopNeeds + Self.shopTable, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "shop", name: "Order Lines")
        let ddl = try await expectSame(table, on: connection, in: "ddl_table_copy", needs: Self.shopNeeds)
        #expect(ddl.contains("CREATE UNLOGGED TABLE shop.\"Order Lines\" ("))
        #expect(ddl.contains("NOT VALID"))
        #expect(ddl.contains("CONSTRAINT price_given NOT NULL"))
        #expect(ddl.contains("(INCREMENT BY 5 START WITH 100)"))
        #expect(ddl.contains("DISABLE TRIGGER touch_again"))
        // One function runs both triggers, and is written once.
        #expect(ddl.components(separatedBy: "FUNCTION shop.touch()\n").count == 2)
        await connection.close()
    }

    /// A copy that showed every row would be worse than none.
    @Test func aTablesRowSecurityIsMadeAgain() async throws {
        let connection = try await freshDatabase("ddl_policies")
        // Roles are the whole server's, so they are there for the copy too.
        _ = try await connection.run(
            #"""
            create role "Row Reader"; create role row_writer;
            create table notes (id int, author name, body text);
            create policy "Own Notes" on notes using (author = current_user);
            create policy reading on notes as restrictive for select to "Row Reader", row_writer using (id > 0);
            create policy adding on notes for insert to row_writer with check (body <> 'it''s');
            create policy changing on notes for update using (id > 1) with check (id > 2);
            create policy removing on notes for delete using (false);
            comment on policy reading on notes is 'who reads';
            alter table notes enable row level security, force row level security;
            create table resting (id int); create policy later on resting using (id = 1);
            create table forced (id int); alter table forced force row level security
            """#, rowLimit: 1)
        func table(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: "public", name: name) }
        let ddl = try await expectSame(table("notes"), on: connection, in: "ddl_policies_copy", needs: "")
        for expected in [
            #"CREATE POLICY "Own Notes" ON public.notes AS PERMISSIVE FOR ALL TO PUBLIC USING ("#,
            #"CREATE POLICY reading ON public.notes AS RESTRICTIVE FOR SELECT TO "Row Reader", row_writer USING ((id > 0));"#,
            "CREATE POLICY adding ON public.notes AS PERMISSIVE FOR INSERT TO row_writer WITH CHECK (",
            "FOR UPDATE TO PUBLIC USING ((id > 1)) WITH CHECK ((id > 2));",
            "FOR DELETE TO PUBLIC USING (false);",
            "ALTER TABLE ONLY public.notes ENABLE ROW LEVEL SECURITY;",
            "ALTER TABLE ONLY public.notes FORCE ROW LEVEL SECURITY;",
            "COMMENT ON POLICY reading ON public.notes IS 'who reads';",
        ] { #expect(ddl.contains(expected), "\(expected)\n\(ddl)") }

        // Off is written as off, with the policies that wait for it.
        let resting = try await expectSame(table("resting"), on: connection, in: "ddl_policies_copy", needs: "")
        #expect(resting.contains("CREATE POLICY later") && !resting.contains("ROW LEVEL SECURITY"))
        let forced = try await expectSame(table("forced"), on: connection, in: "ddl_policies_copy", needs: "")
        #expect(forced.contains("FORCE ROW LEVEL") && !forced.contains("ENABLE ROW LEVEL"))

        // The copy hides what the original hides.
        let copy = try await freshDatabase("ddl_policies_copy")
        _ = try await copy.run(ddl, rowLimit: 1)
        let seen = try await copy.run(
            """
            insert into notes values (1, 'Row Reader', 'mine'), (2, 'row_writer', 'not mine');
            grant select on notes to "Row Reader"; set role "Row Reader"; select body from notes
            """, rowLimit: 10)
        #expect(seen.last?.rows == [["mine"]])
        await copy.close()
        await connection.close()
    }

    @Test func partitionsAndInheritedTablesAreMadeAgain() async throws {
        let parents = """
            create table events (id int not null, at date not null, kind text, primary key (id, at)) partition by range (at);
            create index on events (kind);
            create function noted() returns trigger language plpgsql as $$ begin return new; end $$;
            create trigger noting after insert on events for each row execute function noted();
            create table base (id int, label text)
            """
        let connection = try await freshDatabase("ddl_partitions")
        _ = try await connection.run(
            """
            \(parents);
            create table events_2026 partition of events for values from ('2026-01-01') to ('2027-01-01');
            create table derived (extra int) inherits (base);
            alter table derived alter column label set default 'x', alter column label set not null;
            create table watchers (id int, at date, foreign key (id, at) references events)
            """, rowLimit: 1)
        func table(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: "public", name: name) }
        let whole = try await expectSame(table("events"), on: connection, in: "ddl_partitions_copy", needs: "")
        #expect(whole.contains("PARTITION BY RANGE (at)"))
        let part = try await expectSame(table("events_2026"), on: connection, in: "ddl_partitions_copy", needs: parents)
        #expect(part.contains("ATTACH PARTITION public.events_2026 FOR VALUES FROM ('2026-01-01') TO ('2027-01-01')"))
        let derived = try await expectSame(table("derived"), on: connection, in: "ddl_partitions_copy", needs: parents)
        #expect(derived.contains("INHERITS (public.base)"))
        // The server keeps a key for each partition referred to; the user made one.
        #expect(try await connection.describe(table("watchers")).foreignKeys.count == 1)
        try await expectSame(table("watchers"), on: connection, in: "ddl_partitions_copy", needs: parents)
        await connection.close()
    }

    // MARK: Exports

    private func settings(_ database: String) throws -> ConnectionSettings {
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = database
        return settings
    }

    @Test func aTableComesBackFromItsExportWithTheSameRows() async throws {
        let original = try await freshDatabase("export_rows")
        _ = try await original.run(
            #"""
            create schema shop;
            create table shop."Order Lines" (
              id bigint generated always as identity primary key, code serial, parent bigint references shop."Order Lines",
              "Select" text, price numeric(10, 2), small real, big double precision, ok boolean, raw bytea, doc jsonb,
              tags text[], at timestamptz, span interval, day date, bits bit(3),
              twice numeric generated always as (price * 2) stored, touched int default 0);
            insert into shop."Order Lines" (parent, "Select", price, small, big, ok, raw, doc, tags, at, span, day, bits) values
              (3, 'it''s; -- "x"', 1.50, 0.1, 0.1::float8 + 0.2, true, '\x00ff27', '{"a": "\\ ''"}', '{a,"b,c",null}',
               '2026-11-01 01:30:00.123456-05', '-1 day 02:03:04', '0044-03-15 BC', '101'),
              (1, E'back\\slash\nline ''\u0301 é', 'NaN', '-0', 'Infinity', false, '', 'null', '{}', 'infinity', '1 year', 'infinity', null),
              (null, '', -3, 3.4028235e38, 5e-324, null, null, null, null, null, null, null, '000'),
              (5, null, 0, 1, -1e300, true, null, '1', null, null, null, '2026-01-02', null),
              (5, 'last', 0, 1, 1, true, null, '1', null, null, null, '2026-01-02', null);
            create function shop.touch() returns trigger language plpgsql as $$ begin new.touched := 1; return new; end $$;
            create trigger touching before insert on shop."Order Lines" for each row execute function shop.touch();
            alter table shop."Order Lines" enable row level security, force row level security;
            alter table shop."Order Lines" add constraint later check (price <> 0) not valid;
            select setval(pg_get_serial_sequence('shop."Order Lines"', 'id'), 41);
            alter database export_rows set datestyle = 'SQL, DMY'; alter database export_rows set intervalstyle = 'sql_standard'
            """#, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "shop", name: "Order Lines")
        let rows = #"set extra_float_digits = 3; select * from shop."Order Lines" order by id"#
        let wanted = try await original.run(rows, rowLimit: 100).last?.rows
        #expect(wanted?.count == 5)
        let settings = try settings("export_rows")

        let whole = try await exported(.structureAndData, table, driver: driver) { try await driver.connect(settings) }
        let copy = try await freshDatabase("export_rows_copy")
        _ = try await copy.run("create schema shop", rowLimit: 1)
        do { _ = try await copy.run(whole, rowLimit: 1) } catch { Issue.record("\(error)\n\(whole)") }
        #expect(try await copy.run(rows, rowLimit: 100).last?.rows == wanted)
        #expect(try await copy.ddl(for: table) == original.ddl(for: table))
        #expect(whole.components(separatedBy: "INSERT INTO").count == 4)
        // The counters go on, and the trigger runs again.
        let next = #"insert into shop."Order Lines" (price) values (9) returning id, code, touched"#
        #expect(try await copy.run(next, rowLimit: 1).last?.rows == [["42", "6", "1"]])

        let data = try await exported(.data, table, rowsPerStatement: 100, driver: driver) { try await driver.connect(settings) }
        #expect(!data.contains("CREATE") && !data.contains("twice"))
        _ = try await copy.run(
            #"truncate shop."Order Lines"; alter table shop."Order Lines" disable trigger user, drop constraint later; "# + data,
            rowLimit: 1)
        #expect(try await copy.run(rows, rowLimit: 100).last?.rows == wanted)

        for format in [ResultExport.csv, .json, .excel] {
            let text = try await exported(.data, table, format: format, driver: driver) { try await driver.connect(settings) }
            #expect(text.contains("last"), "\(format)")
        }
        await copy.close()
        await original.close()
    }

    @Test func aPartitionedTableIsExportedWithItsPartitions() async throws {
        let original = try await freshDatabase("export_parts")
        _ = try await original.run(
            """
            create table kinds (kind text primary key); insert into kinds values ('a'), ('b');
            create table events (id int generated by default as identity, at date not null, kind text references kinds, primary key (id, at))
              partition by range (at);
            create index on events (kind);
            create table events_2026 partition of events for values from ('2026-01-01') to ('2027-01-01') partition by range (at);
            create table events_h1 partition of events_2026 for values from ('2026-01-01') to ('2026-07-01');
            create table events_rest partition of events default;
            create function noted() returns trigger language plpgsql as $$ begin return new; end $$;
            create trigger noting after insert on events for each row execute function noted();
            insert into events (at, kind) values ('2026-02-03', 'a'), ('2030-01-01', 'b'), ('2026-03-01', null)
            """, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "public", name: "events")
        let settings = try settings("export_parts")
        let whole = try await exported(.structureAndData, table, driver: driver) { try await driver.connect(settings) }
        let copy = try await freshDatabase("export_parts_copy")
        _ = try await copy.run("create table kinds (kind text primary key); insert into kinds values ('a'), ('b')", rowLimit: 1)
        do { _ = try await copy.run(whole, rowLimit: 1) } catch { Issue.record("\(error)\n\(whole)") }
        let rows = "select tableoid::regclass, * from events order by id"
        #expect(try await copy.run(rows, rowLimit: 10).last?.rows == original.run(rows, rowLimit: 10).last?.rows)
        for name in ["events", "events_2026", "events_h1", "events_rest"] {
            let part = CatalogObject(kind: .table, schema: "public", name: name)
            #expect(try await copy.ddl(for: part) == original.ddl(for: part))
        }
        await copy.close()
        await original.close()
    }

    // MARK: Duplicates

    private func duplicate(
        _ name: String, as copy: TableDuplicate, on connection: any DatabaseConnection
    ) async throws {
        let table = CatalogObject(kind: .table, schema: "Shop", name: name)
        let script = try await connection.script(duplicating: table, as: copy)
        #expect(script.setup.isEmpty && script.finish.isEmpty && script.undo.isEmpty)
        do { _ = try await connection.run(script.create, rowLimit: 1) } catch {
            _ = try? await connection.run("rollback", rowLimit: 1)
            Issue.record("\(error)\n\(script.create)")
        }
    }

    private static let toDuplicate = #"""
        create schema "Shop"; set search_path = "Shop";
        create table makers (id int primary key);
        insert into makers values (1);
        create function touch() returns trigger language plpgsql as 'begin new.touched := new.touched + 1; return new; end';
        create sequence shared;
        create table "Order" (
          gone int, id serial primary key, "It's" smallserial, always int generated always as identity (start 5 increment 5),
          shared int default nextval('shared'), parent int constraint up references "Order", maker int constraint made references makers on delete cascade,
          price int constraint positive check (price > 0), twice int generated always as (price * 2) stored,
          touched int not null default 0, owner text default current_user, unique (price, id)
        ) with (fillfactor = 70);
        alter table "Order" drop column gone;
        create index cheap on "Order" (price) where price < 10;
        comment on table "Order" is 'it''s'; comment on column "Order".price is 'p'; comment on index cheap is 'c';
        insert into "Order" (parent, maker, price) values (null, 1, 3), (1, 1, 4), (1, 1, 5), (1, 1, 6);
        delete from "Order" where id = 4;
        alter table "Order" add constraint late check (price > 3) not valid;
        comment on constraint made on "Order" is 'm';
        create trigger touching before insert or update of price on "Order" for each row when (new.price > 0) execute function touch();
        create trigger off before insert on "Order" for each row execute function touch();
        alter table "Order" disable trigger off; comment on trigger off on "Order" is 'o';
        create policy mine on "Order" using (owner = current_user and '"Order".id' <> '' and exists (
          select 1 from makers m where m.id = "Order".maker));
        comment on policy mine on "Order" is 'y';
        alter table "Order" enable row level security;
        """#

    @Test func aTableIsDuplicatedWithItsRows() async throws {
        let connection = try await freshDatabase("duplicate_rows")
        _ = try await connection.run(Self.toDuplicate, rowLimit: 1)
        let original = CatalogObject(kind: .table, schema: "Shop", name: "Order")
        let copy = CatalogObject(kind: .table, schema: "Shop", name: "Copy of \"it\"")
        let ddl = try await connection.ddl(for: original)
        let rows = "select * from \"Order\" order by id"
        let wanted = try await connection.run(rows, rowLimit: 100).last?.rows
        #expect(wanted?.count == 3)

        try await duplicate(
            "Order", as: .init(name: copy.name, includesRows: true, parts: Set(TableDuplicate.Part.allCases)), on: connection)
        let copied = #"select * from "Copy of ""it""" order by id"#
        #expect(try await connection.run(copied, rowLimit: 100).last?.rows == wanted)
        // The original is as it was, its counters too.
        #expect(try await connection.ddl(for: original) == ddl)
        #expect(try await connection.run(rows, rowLimit: 100).last?.rows == wanted)

        let (old, new) = (try await connection.describe(original), try await connection.describe(copy))
        #expect(new.columns.map(\.name) == old.columns.map(\.name) && new.columns.map(\.type) == old.columns.map(\.type))
        #expect(new.comment == "it's" && new.columns.map(\.comment) == old.columns.map(\.comment))
        #expect(new.primaryKey?.columns == ["id"] && new.uniqueConstraints.map(\.columns) == [["price", "id"]])
        #expect(Set(new.checks.map(\.definition)) == Set(old.checks.map(\.definition)) && new.checks.count == 2)
        #expect(new.indexes.count == old.indexes.count && new.indexes.contains { $0.predicate != nil && $0.comment == "c" })
        // A key into itself is into the copy; the other goes where it went.
        #expect(new.foreignKeys.map(\.name) == ["made", "up"] && new.foreignKeys.map(\.referencedTable) == ["makers", copy.name])
        #expect(new.foreignKeys[0].onDelete == "CASCADE" && new.foreignKeys[0].comment == "m")
        #expect(new.triggers.map(\.name) == ["off", "touching"] && new.triggers.map(\.isEnabled) == [false, true])
        #expect(new.triggers[0].comment == "o")
        let made = try await connection.ddl(for: copy)
        #expect(made.contains("fillfactor='70'") && made.contains("ENABLE ROW LEVEL SECURITY"))
        #expect(made.contains(#"(m.id = "Copy of ""it""".maker)"#) && made.contains(#"'"Order".id'"#), "\(made)")

        // It counts on by itself, past the row that was deleted; the shared sequence is still shared.
        let insert = #"insert into "Copy of ""it""" (price) values (9) returning id, "It's", always, shared, touched"#
        #expect(try await connection.run(insert, rowLimit: 1).last?.rows == [["5", "5", "25", "5", "1"]])
        #expect(
            try await connection.run(#"insert into "Order" (price) values (9) returning id, "It's", always, shared"#, rowLimit: 1).last?.rows
                == [["5", "5", "25", "6"]])
        // Nothing of the copy hangs on the original.
        _ = try await connection.run(#"drop table "Order""#, rowLimit: 1)
        await connection.close()
    }

    @Test func aTableIsDuplicatedWithoutItsRowsOrWhatWasNotAskedFor() async throws {
        let connection = try await freshDatabase("duplicate_bare")
        _ = try await connection.run(Self.toDuplicate, rowLimit: 1)
        try await duplicate("Order", as: .init(name: "bare", includesRows: false), on: connection)
        let copy = CatalogObject(kind: .table, schema: "Shop", name: "bare")
        let new = try await connection.describe(copy)
        #expect(new.foreignKeys.isEmpty && new.triggers.isEmpty && new.checks.count == 2)
        #expect(try await !connection.ddl(for: copy).contains("POLICY"))
        #expect(
            try await connection.run(#"insert into bare (price) values (9) returning id, "It's", always"#, rowLimit: 1).last?.rows
                == [["1", "1", "5"]])
        #expect(try await connection.run("select count(*) from bare", rowLimit: 1).last?.rows == [["1"]])
        // A name that is there is refused, and one the server would cut short too.
        let table = CatalogObject(kind: .table, schema: "Shop", name: "Order")
        let again = try await connection.script(duplicating: table, as: .init(name: "bare", includesRows: true))
        await #expect(throws: DatabaseError.self) { try await connection.run(again.create, rowLimit: 1) }
        _ = try await connection.run("rollback", rowLimit: 1)
        await #expect(throws: DatabaseError.self) {
            try await connection.script(duplicating: table, as: .init(name: String(repeating: "é", count: 32), includesRows: true))
        }
        await connection.close()
    }

    /// Row security that hides rows from this user is an error, not a copy with rows missing.
    @Test func rowsThatCannotBeSeenAreNotLeftOutSilently() async throws {
        let connection = try await freshDatabase("duplicate_hidden")
        _ = try await connection.run(
            Self.toDuplicate + """
                ;create role duplicator; grant all on schema "Shop" to duplicator; grant all on all tables in schema "Shop" to duplicator;
                grant all on all sequences in schema "Shop" to duplicator; set role duplicator
                """, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "Shop", name: "Order")
        let script = try await connection.script(duplicating: table, as: .init(name: "seen", includesRows: true))
        await #expect(throws: DatabaseError.self) { try await connection.run(script.create, rowLimit: 1) }
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await connection.run("select to_regclass('seen')", rowLimit: 1).last?.rows == [[nil]])
        _ = try await connection.run("reset role; drop owned by duplicator; drop role duplicator", rowLimit: 1)
        await connection.close()
    }

    @Test func aPartitionedTableAndAPartitionBecomePlainTables() async throws {
        let connection = try await freshDatabase("duplicate_parts")
        _ = try await connection.run(
            """
            create schema "Shop"; set search_path = "Shop";
            create table events (id int generated by default as identity, day int, primary key (id, day)) partition by range (day);
            create table early partition of events for values from (0) to (10);
            create table later partition of events for values from (10) to (20);
            insert into events (day) values (1), (2), (11)
            """, rowLimit: 1)
        try await duplicate("events", as: .init(name: "all_events", includesRows: true), on: connection)
        #expect(
            try await connection.run("insert into all_events (day) values (99) returning id", rowLimit: 1).last?.rows == [["4"]])
        #expect(try await connection.run("select count(*) from all_events", rowLimit: 1).last?.rows == [["4"]])
        try await duplicate("early", as: .init(name: "early_copy", includesRows: true), on: connection)
        #expect(try await connection.run("select id, day from early_copy order by id", rowLimit: 9).last?.rows == [["1", "1"], ["2", "2"]])
        await connection.close()
    }

    @Test func aViewIsExportedAsRowsAndAForeignTableNeverWithItsStructure() async throws {
        let original = try await freshDatabase("export_view")
        _ = try await original.run("create view answers as select 42 as n, 'x' as \"T\"", rowLimit: 1)
        let settings = try settings("export_view")
        let view = CatalogObject(kind: .view, schema: "public", name: "answers")
        let text = try await exported(.data, view, driver: driver) { try await driver.connect(settings) }
        #expect(text == "INSERT INTO public.answers (n, \"T\") VALUES\n(42, 'x');\n")
        #expect(TableExport.choices(for: .foreignTable) == [.structure, .data])
        await original.close()
    }

    @Test func viewsRoutinesAndForeignTablesAreMadeAgain() async throws {
        let needs = """
            create schema shop; create type shop.size as enum ('s', 'l');
            create table shop.orders (id int primary key, note text);
            create foreign data wrapper nowhere; create server away foreign data wrapper nowhere
            """
        let connection = try await freshDatabase("ddl_others")
        _ = try await connection.run(
            #"""
            \#(needs);
            create view shop.recent with (security_barrier) as select id, note as "The Note" from shop.orders where id > 5
              with local check option;
            comment on view shop.recent is 'recent ones'; comment on column shop.recent."The Note" is 'said';
            create materialized view shop.counted as select count(*) as n from shop.orders with no data;
            create unique index counted_n on shop.counted (n);
            create function shop.add(a int, b int default 2) returns int language sql as 'select a + b';
            create function shop.add(a shop.size) returns text language sql as $$ select 'one'::text $$;
            create procedure shop.tidy(inout n int) language plpgsql as $$ begin n := 1; end $$;
            create aggregate shop.total(int) (sfunc = int4pl, stype = int);
            comment on function shop.add(int, int) is 'adds';
            create foreign table shop.far (id int options (col 'it''s') not null) server away options (place 'x y')
            """#, rowLimit: 1)

        let catalog = try await connection.catalog()
        let shop = try #require(catalog.first { $0.name == "shop" })
        #expect(
            shop.children.map { "\($0.kind) \($0.name)" } == [
                "materialized view counted", "foreign table far", "table orders", "view recent", "function add",
                "function add", "procedure tidy",
            ])
        let routines = shop.children.filter { $0.signature != nil }
        #expect(routines.map(\.signature) == ["a integer, b integer", "a shop.size", "INOUT n integer"])
        #expect(routines.prefix(2).map(\.detail) == ["integer", "text"])

        // Whatever the catalog lists, its DDL makes again.
        for node in shop.children where node.name != "orders" {
            let object = try #require(CatalogObject(node, schema: "shop"))
            let ddl = try await expectSame(object, on: connection, in: "ddl_others_copy", needs: needs)
            if node.name == "recent" { #expect(ddl.contains("security_barrier") && ddl.contains("check_option")) }
            if node.name == "counted" { #expect(ddl.contains("WITH NO DATA") && ddl.contains("counted_n")) }
            if node.signature == "a integer, b integer" {
                #expect(ddl.contains("COMMENT ON FUNCTION shop.add(a integer, b integer) IS 'adds'"))
            }
        }
        // Without its arguments an overloaded name says too little.
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.ddl(for: CatalogObject(kind: .function, schema: "shop", name: "add"))
        }
        #expect(error?.message.contains("arguments") == true)
        await connection.close()
    }

    /// What Edit View runs: its options come along, and what is not in it stays.
    @Test func aViewIsReplacedInPlace() async throws {
        let connection = try await freshDatabase("replaced")
        _ = try await connection.run(
            """
            create schema "My Shop"; set search_path = "My Shop";
            create table orders (id int, note text);
            create view "Late" with (security_barrier = true) as select id, note as "The Note" from orders where id > 5;
            comment on view "Late" is 'kept';
            create function f() returns trigger language plpgsql as $$ begin return new; end $$;
            create trigger t instead of insert on "Late" for each row execute function f();
            create materialized view sums as select count(*) from orders;
            """, rowLimit: 1)
        let view = CatalogObject(kind: .view, schema: "My Shop", name: "Late")
        let before = try await connection.ddl(for: view)
        let definition = try await connection.viewDefinition(of: view)
        #expect(definition.query.hasPrefix("SELECT id") && definition.query.contains("> 5") && definition.tail.isEmpty)
        #expect(try QueryText.viewQuery(definition.query, dialect: driver.dialect) == definition.query)
        let sql = definition.statement(with: definition.query)
        _ = try await connection.run(sql, rowLimit: 1)
        #expect(try await connection.ddl(for: view) == before)
        let changed = definition.query.replacingOccurrences(of: "> 5", with: "> 6") + " -- why"
        _ = try await connection.run(definition.statement(with: changed), rowLimit: 1)
        let after = try await connection.ddl(for: view)
        #expect(after == before.replacingOccurrences(of: "> 5", with: "> 6"))
        #expect(after.contains("kept") && after.contains("CREATE TRIGGER") && after.contains("security_barrier"))
        await #expect(throws: DatabaseError.self) {
            try await connection.viewDefinition(of: CatalogObject(kind: .table, schema: "My Shop", name: "orders"))
        }
        await connection.close()
    }

    /// What Edit runs for a materialized view: the new one has all the old one had, and no more.
    @Test func aMaterializedViewIsMadeAgainWithAllItHad() async throws {
        let connection = try await freshDatabase("recreated")
        _ = try await connection.run(
            """
            drop role if exists "The Owner"; drop role if exists reader; drop role if exists later;
            create role "The Owner"; create role reader; create role later;
            create schema "My Shop"; set search_path = "My Shop";
            grant all on schema "My Shop" to "The Owner";
            create table orders (id int, note text, size int); insert into orders values (1, 'it''s', 2), (7, 'x', 3);
            grant select on orders to "The Owner";
            create materialized view "Sums" with (fillfactor = 70) as select id, note as "The Note", size from orders where id > 5;
            create unique index "By Id" on "Sums" (id); create index on "Sums" (lower("The Note")) where size > 1;
            alter materialized view "Sums" cluster on "By Id";
            alter materialized view "Sums" alter column "The Note" set statistics 500;
            alter materialized view "Sums" alter column "The Note" set storage external;
            alter materialized view "Sums" alter column size set (n_distinct = 5);
            create statistics "My Shop".sizes on id, size from "Sums";
            comment on materialized view "Sums" is 'it''s kept'; comment on column "Sums"."The Note" is 'noted';
            comment on index "By Id" is 'unique';
            grant select on "Sums" to reader with grant option; grant select (id) on "Sums" to public;
            alter materialized view "Sums" owner to "The Owner";
            revoke truncate on "Sums" from "The Owner";
            -- What a view made from now on would have, and this one has not.
            alter default privileges grant select on tables to later;
            """, rowLimit: 1)
        let view = CatalogObject(kind: .materializedView, schema: "My Shop", name: "Sums")
        func facts() async throws -> [[String?]] {
            try await connection.run(
                """
                select pg_get_userbyid(relowner), (select string_agg(a::text, ' ' order by a::text) from unnest(relacl) a),
                  (select string_agg(attname || coalesce(attstattarget, -1) || attstorage::text
                                     || (select coalesce(string_agg(o, ' '), '') from unnest(attoptions) o where o not like 'pg\\_attver=%')
                                     || coalesce(attacl::text, ''), ' ' order by attnum)
                   from pg_attribute where attrelid = c.oid and attnum > 0),
                  (select string_agg(indexrelid::regclass::text || indisclustered, ' ' order by indexrelid::regclass::text)
                   from pg_index where indrelid = c.oid),
                  (select string_agg(pg_get_statisticsobjdef(oid), ' ') from pg_statistic_ext where stxrelid = c.oid),
                  relispopulated::text
                from pg_class c where oid = '"My Shop"."Sums"'::regclass
                """, rowLimit: 5).first?.rows ?? []
        }
        let (before, ddl) = (try await facts(), try await connection.ddl(for: view))
        #expect(before.count == 1 && before[0].allSatisfy { $0 != nil })
        let definition = try await connection.viewDefinition(of: view)
        #expect(definition.recreation != nil && definition.tail.isEmpty)
        #expect(definition.recreation?.restore.contains { $0.contains("pg_attver") } == false)
        let changed = definition.query.replacingOccurrences(of: "> 5", with: "> 0") + " -- why"
        _ = try await connection.run(definition.statement(with: changed), rowLimit: 1)
        #expect(try await facts() == before)
        #expect(try await connection.ddl(for: view) == ddl.replacingOccurrences(of: "> 5", with: "> 0"))
        #expect(try await connection.run("select count(*) from \"My Shop\".\"Sums\"", rowLimit: 1).first?.rows.first?[0] == "2")
        #expect(try await connection.viewDefinition(of: view).recreation == definition.recreation)

        // A query that fails, or a view on it, leaves it as it was.
        await #expect(throws: DatabaseError.self) { try await connection.run(definition.statement(with: "select 1/0 as id"), rowLimit: 1) }
        _ = try await connection.run("rollback; create view \"My Shop\".on_it as select id from \"My Shop\".\"Sums\"", rowLimit: 1)
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.run(definition.statement(with: changed), rowLimit: 1)
        }
        #expect(error?.detail?.contains("on_it") == true)
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await facts() == before)

        // Never filled, it is not filled by an edit.
        _ = try await connection.run("refresh materialized view \"My Shop\".\"Sums\" with no data", rowLimit: 1)
        let empty = try await connection.viewDefinition(of: view)
        #expect(empty.tail == "WITH NO DATA")
        _ = try await connection.run("drop view \"My Shop\".on_it", rowLimit: 1)
        _ = try await connection.run(empty.statement(with: changed), rowLimit: 1)
        #expect(try await facts().first?.last == "false")
        await connection.close()
    }

    /// Someone who does not own the server can edit what a role of theirs owns.
    @Test func aMemberOfItsOwnerMakesAMaterializedViewAgain() async throws {
        let connection = try await freshDatabase("recreated_by_member")
        _ = try await connection.run(
            """
            drop role if exists team; drop role if exists member; create role team; create role member in role team;
            create schema work authorization team; set role member;
            create materialized view work.m as select 1 as id; alter materialized view work.m owner to team;
            grant select on work.m to public;
            """, rowLimit: 1)
        let definition = try await connection.viewDefinition(of: CatalogObject(kind: .materializedView, schema: "work", name: "m"))
        _ = try await connection.run(definition.statement(with: "select 2 as id"), rowLimit: 1)
        let row = try await connection.run(
            "select pg_get_userbyid(relowner), relacl::text, (select id::text from work.m) from pg_class where oid = 'work.m'::regclass",
            rowLimit: 1).first?.rows.first
        #expect(row?[0] == "team" && row?[1]?.contains("=r/team") == true && row?[2] == "2")
        await connection.close()
    }

    /// What saving a new view runs, its query ending in a comment.
    @Test func aNewViewIsMadeOfItsQuery() async throws {
        let connection = try await freshDatabase("new_views")
        for (kind, name) in [(CatalogObject.Kind.view, "One View"), (.materializedView, "kept")] {
            let view = CatalogObject(kind: kind, schema: "public", name: name)
            let query = try QueryText.viewQuery("-- first\nselect ';' as a; -- done", dialect: driver.dialect)
            _ = try await connection.run(QueryText.createView(view, as: query + " -- end", dialect: driver.dialect), rowLimit: 1)
            #expect(try await connection.describe(view).columns.map(\.name) == ["a"])
        }
        await connection.close()
    }

    /// What the tab shows is still the same view to the server.
    @Test func aViewLaidOutIsTheSameView() async throws {
        let connection = try await freshDatabase("laid_out")
        _ = try await connection.run("create table orders (id int, note text, at timestamptz)", rowLimit: 1)
        let queries = [
            "with recent as (select * from orders where at > now() - interval '1 day'), n as (select 1 as one) select r.id, count(*) filter (where r.id > 5) as c, string_agg(r.note, ', ' order by r.id) from recent r join orders o using (id) left join n on n.one = o.id and o.id > 2 group by r.id having count(*) > 1 order by r.id limit 5",
            "select id, case when id between 1 and 5 then 'low' when id is distinct from 7 then left(note, 2) else 'x' end as size, row_number() over (partition by note order by id rows between 1 preceding and current row) from orders where (id = 1 or id = 2) and extract(year from at) = 2026 and id in (select id from orders where id > 5)",
            "select id from orders union all (select 5 order by 1 limit 1) except select 6",
            "select distinct on (o.note) o.note, l.n from orders o cross join lateral (select count(*) as n from orders i where i.id = o.id) l order by o.note, o.id desc",
        ]
        for (index, query) in queries.enumerated() {
            let view = CatalogObject(kind: .view, schema: "public", name: "v\(index)")
            _ = try await connection.run("create view v\(index) as \(query)", rowLimit: 1)
            let before = try await connection.ddl(for: view)
            let definition = try await connection.viewDefinition(of: view)
            let shown = SQLFormatter.format(definition.query, dialect: driver.dialect)
            #expect(SQLFormatter.format(shown, dialect: driver.dialect) == shown)
            #expect(shown.filter { !$0.isWhitespace } == definition.query.filter { !$0.isWhitespace })
            _ = try await connection.run(definition.statement(with: shown), rowLimit: 1)
            #expect(try await connection.ddl(for: view) == before)
        }
        await connection.close()
    }

    @Test func aMaterializedViewIsRefreshed() async throws {
        let connection = try await freshDatabase("refreshed")
        _ = try await connection.run(
            "create table orders (id int); create materialized view sums as select count(*)::int as n from orders; insert into orders values (1)",
            rowLimit: 1)
        let view = CatalogObject(kind: .materializedView, schema: "public", name: "sums")
        func refresh(_ options: Set<DriverCapabilities.Option> = []) async throws {
            _ = try await connection.run(TableChange.refresh.sql(view, options: options, driver: driver), rowLimit: 1)
        }
        func count() async throws -> String? { try await connection.run("select n from sums", rowLimit: 1).first?.rows.first?[0] }
        #expect(try await count() == "0")
        try await refresh()
        #expect(try await count() == "1")
        // The server says what CONCURRENTLY needs.
        let error = await #expect(throws: DatabaseError.self) { try await refresh([.concurrently]) }
        #expect(error?.hint?.contains("unique index") == true)
        _ = try await connection.run("create unique index on sums (n); insert into orders values (2)", rowLimit: 1)
        try await refresh([.concurrently])
        #expect(try await count() == "2")
        _ = try await connection.run(TableChange.drop.sql(view, options: [], driver: driver), rowLimit: 1)
        await connection.close()
    }

    /// Canceled, it keeps the rows it had.
    @Test func aRefreshCanBeCanceled() async throws {
        let connection = try await freshDatabase("refresh_canceled")
        _ = try await connection.run(
            "create table waits (s int); create materialized view slow as select pg_sleep(s)::text, s from waits; insert into waits values (30)",
            rowLimit: 1)
        let view = CatalogObject(kind: .materializedView, schema: "public", name: "slow")
        let sql = TableChange.refresh.sql(view, options: [], driver: driver)
        let refreshing = Task { try await connection.run(sql, rowLimit: 1) }
        // A cancel before the statement starts is lost, so it is sent until it takes.
        let canceling = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                connection.cancel()
            }
        }
        let error = await #expect(throws: DatabaseError.self) { try await refreshing.value }
        canceling.cancel()
        await canceling.value
        #expect(error?.kind == .canceled)
        #expect(try await connection.run("select count(*) from slow", rowLimit: 1).first?.rows == [["0"]])
        await connection.close()
    }

    @Test func aRoutineIsChangedInOneTransaction() async throws {
        let connection = try await freshDatabase("routine_edit")
        _ = try await connection.run(
            """
            create function add(a int, b int) returns int language sql as 'select a + b';
            create function add(a text) returns text language sql as 'select a';
            comment on function add(int, int) is 'adds'
            """, rowLimit: 1)
        let add = CatalogObject(kind: .function, schema: "public", name: "add", signature: "a integer, b integer")
        let before = try await connection.routine(add)
        #expect(before.warnings.isEmpty && before.sql.contains("'adds'"))
        #expect(driver.dialect.routineCreated(by: before.sql) == CatalogObject(kind: .function, schema: "public", name: "add"))
        let text = before.sql.replacingOccurrences(of: "a + b", with: "a - b").replacingOccurrences(of: "'adds'", with: "'takes'")
        _ = try await connection.run(driver.script(changing: add, to: text).sql, rowLimit: 1)
        #expect(try await connection.routine(add).sql == text)

        // The comment fails, and takes the change back with it.
        let bad = text.replacingOccurrences(of: "a - b", with: "a * b").replacingOccurrences(of: "COMMENT ON FUNCTION public.", with: "COMMENT ON FUNCTION gone.")
        await #expect(throws: DatabaseError.self) {
            try await connection.run(driver.script(changing: add, to: bad).sql, rowLimit: 1)
        }
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await connection.routine(add).sql == text)
        await connection.close()
    }

    @Test func aCallRunsAsItIs() async throws {
        let connection = try await freshDatabase("routine_calls")
        _ = try await connection.run(
            """
            create function pick(a int, "B c" timestamp default now()) returns int language sql as 'select a';
            create function pick(a text) returns text language sql as 'select a';
            create function sums(a int default 1 + 2, b text default 'it''s')
              returns int language sql as 'select a';
            create function many(int, variadic rest text[]) returns int language sql as 'select $1';
            create function touch() returns trigger language plpgsql as $$ begin return new; end $$;
            create procedure back(a int, inout b int) language plpgsql as $$ begin b := 7; end $$
            """, rowLimit: 1)
        let nodes = try #require(try await connection.catalog().first { $0.name == "public" }).children
        #expect(nodes.count == 6)
        for node in nodes {
            let sql = driver.call(node, named: "public.\(node.name)")
            guard node.name != "touch" else {
                #expect(sql == nil)
                continue
            }
            let results = try await connection.run(try #require(sql), rowLimit: 10)
            if node.name == "back" {
                #expect(sql == "CALL public.back(\n    NULL::integer, -- a\n    NULL::integer -- b INOUT\n);\n")
                #expect(results.last?.rows == [["7"]])
            }
            if node.name == "sums" {
                #expect(results.last?.rows == [["3"]] && sql?.contains("(1 + 2)::integer, -- a (optional)") == true, "\(sql ?? "")")
            }
            if node.name == "many" {
                #expect(sql == "SELECT public.many(\n    NULL::integer,\n    VARIADIC NULL::text[] -- rest\n);\n")
            }
        }
        await connection.close()
    }

    @Test func aTemplateRunsAsItIs() async throws {
        let connection = try await freshDatabase("templates")
        _ = try await connection.run(#"create schema "My Shop""#, rowLimit: 1)
        let kinds: [CatalogObject.Kind] = [.view, .materializedView, .function, .procedure]
        for (index, kind) in kinds.enumerated() {
            let sql = try #require(driver.template(creating: kind, named: "\"My Shop\".t\(index)"))
            _ = try await connection.run(sql, rowLimit: 1)
        }
        let made = try await connection.catalog().first { $0.name == "My Shop" }?.children ?? []
        #expect(made.map(\.name) == ["t0", "t1", "t2", "t3"])
        #expect(made.map(\.kind) == kinds.map(\.rawValue))
        #expect(driver.hasSchemas && driver.template(creating: .table, named: "t") == nil)

        // Every body one can start with is one the server takes and runs.
        let returns = [("integer", false), ("date", true), ("void", false)]
        for (index, (type, isSet)) in returns.enumerated() {
            for language in ["plpgsql", "sql"] {
                let header = RoutineHeader(
                    kind: .function, name: "\(language)\(index)", returns: type, returnsSet: isSet, language: language)
                _ = try await connection.run(
                    "create function \(header.name)() returns \(isSet ? "setof " : "")\(type) language \(language) "
                        + "as $$\n\(driver.startingBody(for: header))\n$$; select * from \(header.name)()", rowLimit: 5)
            }
        }
        let header = RoutineHeader(
            kind: .function, name: "f", arguments: [.init(mode: "OUT", name: "a", type: "int")], returns: "integer",
            language: "plpgsql")
        _ = try await connection.run(
            "create function f(out a int) returns integer language plpgsql as $$\(driver.startingBody(for: header))$$; select f()",
            rowLimit: 5)
        await connection.close()
    }

    /// Since version 17 a partition has its parent's identity column, and
    /// may not bring one of its own when it is attached.
    @Test func aPartitionLeavesTheIdentityToItsParent() async throws {
        let parent = "create table events (id bigint generated always as identity, at date) partition by range (at)"
        let connection = try await freshDatabase("ddl_identity")
        _ = try await connection.run(
            "\(parent); create table events_2026 partition of events for values from ('2026-01-01') to ('2027-01-01')",
            rowLimit: 1)
        let part = CatalogObject(kind: .table, schema: "public", name: "events_2026")
        let ddl = try await expectSame(part, on: connection, in: "ddl_identity_copy", needs: parent)
        #expect(!ddl.contains("IDENTITY"))
        let whole = CatalogObject(kind: .table, schema: "public", name: "events")
        #expect(try await connection.ddl(for: whole).contains("GENERATED ALWAYS AS IDENTITY"))
        await connection.close()
    }

    /// Run in another session, whose temporary schema has another name.
    @Test func aTemporaryTableIsMadeAgain() async throws {
        func table(on connection: any DatabaseConnection) async throws -> CatalogObject {
            let schema = try await connection.run(
                "select nspname from pg_namespace where oid = pg_my_temp_schema()", rowLimit: 1).first?.rows.first?.first
            return CatalogObject(kind: .table, schema: try #require(schema ?? nil), name: "scratch")
        }
        let connection = try await freshDatabase("ddl_temporary")
        _ = try await connection.run(
            """
            create temporary table scratch (id serial, note text);
            create index by_note on scratch (note); comment on index by_note is 'an index'
            """, rowLimit: 1)
        let ddl = try await connection.ddl(for: try await table(on: connection))
        let copy = try await connect()
        _ = try await copy.run(ddl, rowLimit: 1)
        let again = try await copy.ddl(for: try await table(on: copy))
        #expect(again == ddl, "\(again)\n\(ddl)")
        await copy.close()
        await connection.close()
    }

    /// Stopped while it waits to look a table up, reading a definition must
    /// not take the user's transaction with it.
    @Test func stoppingALookupKeepsTheTransaction() async throws {
        let connection = try await freshDatabase("ddl_stopped")
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = "ddl_stopped"
        let blocker = try await driver.connect(settings)
        _ = try await connection.run("create table kept (id int); begin; insert into kept values (1)", rowLimit: 1)
        _ = try await blocker.run("begin; lock table pg_catalog.pg_class in access exclusive mode", rowLimit: 1)
        let reading = Task { try await connection.ddl(for: CatalogObject(kind: .table, schema: "public", name: "kept")) }
        try await Task.sleep(for: .milliseconds(300))
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await reading.value }
        #expect(error?.kind == .canceled)
        _ = try await blocker.run("rollback", rowLimit: 1)
        #expect(try await connection.run("select id from kept", rowLimit: 1).first?.rows == [["1"]])
        _ = try await connection.run("commit", rowLimit: 1)
        await blocker.close()
        await connection.close()
    }

    /// The server's own thousands are not read each time the panel is.
    @Test func theCatalogLeavesOutTheServersOwnRoutines() async throws {
        let connection = try await connect()
        let system = try await connection.catalog().filter { driver.isSystemSchema($0.name) }
        #expect(system.contains { $0.name == "pg_catalog" && !$0.children.isEmpty })
        #expect(system.allSatisfy { $0.children.allSatisfy { $0.signature == nil } })
        await connection.close()
    }

    /// A temporary function is its session's alone, and goes when that ends.
    @Test func theCatalogLeavesOutTemporaryRoutines() async throws {
        let other = try await freshDatabase("temporary_routines")
        _ = try await other.run(
            """
            create function pg_temp.passing(x int) returns int language sql as 'select x';
            create function public.lasting(x int) returns int language sql as 'select x'
            """, rowLimit: 1)
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = "temporary_routines"
        let connection = try await driver.connect(settings)
        for reader in [connection, other] {
            let routines = try await reader.catalog().flatMap(\.children).filter { $0.signature != nil }
            #expect(routines.map(\.name) == ["lasting"])
            #expect(routines.first?.parameters?.map(\.name) == ["x"])
        }
        await connection.close()
        await other.close()
    }

    /// Reading leaves the session, and the transaction it is in, alone.
    @Test func readingADefinitionLeavesTheSessionAsItWas() async throws {
        let connection = try await freshDatabase("ddl_session")
        _ = try await connection.run(
            "create table kept (id int); create function f() returns int language sql as 'select 1'", rowLimit: 1)
        // No schema: the one unqualified names land in.
        let table = CatalogObject(kind: .table, name: "kept")
        let outside = try await connection.ddl(for: table)
        #expect(outside.hasPrefix("CREATE TABLE public.kept ("))
        #expect(try await connection.ddl(for: CatalogObject(kind: .function, name: "f")).contains("public.f()"))
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(await connection.currentSchema() == "public")

        _ = try await connection.run("begin; insert into kept values (1)", rowLimit: 1)
        #expect(try await connection.ddl(for: table) == outside)
        _ = try await connection.catalog()
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        #expect(await connection.currentSchema() == "public")
        _ = try await connection.run("commit", rowLimit: 1)
        #expect(try await connection.run("select id from kept", rowLimit: 1).first?.rows == [["1"]])

        let error = await #expect(throws: DatabaseError.self) {
            try await connection.describe(CatalogObject(kind: .table, schema: "public", name: "it's \\ gone"))
        }
        #expect(error?.message == "There is no table public.it's \\ gone.")
        #expect(await connection.reasonToStayOpen() == nil)
        await connection.close()
    }

    // MARK: Changing a table

    /// Runs what a draft makes of a table, and expects the table it asks
    /// for, with nothing left to change. Returns the statements.
    @discardableResult
    private func apply(
        to table: CatalogObject = PostgresDriverTests.orders, on connection: any DatabaseConnection,
        _ edit: (inout TableDraft) throws -> Void
    ) async throws -> String {
        var draft = TableDraft(editing: table, try await connection.describe(table))
        try edit(&draft)
        let script = try driver.script(for: draft)
        #expect(script.isAtomic)
        do {
            _ = try await connection.run(script.sql, rowLimit: 1)
        } catch {
            Issue.record("\(error)\n\(script.sql)")
            _ = try await connection.run("rollback", rowLimit: 1)
            return script.sql
        }
        let made = try await connection.describe(table)
        #expect(Shape(made) == Shape(draft), "\(script.sql)")
        #expect(try driver.script(for: TableDraft(editing: table, made)).statements.isEmpty)
        return script.sql
    }

    private static let orders = CatalogObject(kind: .table, schema: "shop", name: "Order Lines")

    /// The server's own list, so a version that reserves another word fails this.
    @Test func everyReservedWordCanBeAName() async throws {
        let connection = try await freshDatabase("reserved_words")
        let listed = try await connection.run(
            "select word from pg_get_keywords() where catcode in ('R', 'T') order by word", rowLimit: .max)
        let words = listed[0].rows.compactMap { $0[0] }
        #expect(words.count > 90)
        #expect(Set(words).subtracting(driver.dialect.reservedWords).sorted() == [])

        let table = CatalogObject(kind: .table, schema: "public", name: "user")
        var draft = TableDraft(creating: table)
        draft.columns = words.map { .init(.init(name: $0, type: "integer")) }
        draft.uniqueConstraints = [.init(.init(name: "both", columns: ["user", "verbose"]))]
        let sql = try driver.script(for: draft).sql
        _ = try await connection.run(sql, rowLimit: 1)
        let made = try await connection.describe(table)
        #expect(made.columns.map(\.name) == words)
        #expect(made.uniqueConstraints.map(\.name) == ["both"])
        #expect(made.uniqueConstraints.map(\.columns) == [["user", "verbose"]])
        await connection.close()
    }

    /// What the designer tab does: rows edited, and what rests on a dropped
    /// column dropped with it.
    @Test func aDesignIsApplied() async throws {
        let connection = try await freshDatabase("design_rows")
        let table = CatalogObject(kind: .table, schema: "public", name: "New One")
        var new = TableDesign(creating: table)
        let id = new.addColumn(.init(name: "id", type: "bigint", generation: .identity(always: true)))
        for name in ["a", "b", "c", "d"] { new.addColumn(.init(name: name, type: "integer", comment: "it's \(name)")) }
        new.setInKey(id, true)
        _ = try await connection.run(try driver.script(for: new.draft()).sql, rowLimit: 1)
        _ = try await connection.run(
            """
            alter table "New One" add unique (a) include (d), add check (c > 0), add foreign key (b) references "New One" (id);
            create index by_c on "New One" (c); create index lower_c on "New One" ((c + 1));
            insert into "New One" (a, b, c, d) values (1, 1, 1, 1)
            """, rowLimit: 1)
        let before = try await connection.describe(table)
        // The tab compares the two to see whether somebody changed the table.
        #expect(try await connection.describe(table) == before)

        var design = TableDesign(editing: table, before)
        #expect(!design.isEdited)
        design[1]?.name = "b"
        design[2]?.name = "a"
        design.drop(3)
        design.drop(4)
        design.addColumn(.init(name: "c", type: "text", isNullable: false, defaultValue: "'new'"))
        #expect(design.warnings.count == 4)
        _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
        let made = try await connection.describe(table)
        #expect(made.columns.map(\.name) == ["id", "b", "a", "c"])
        #expect(made.columns[1].comment == "it's a")
        #expect(made.primaryKey?.columns == ["id"] && made.uniqueConstraints.isEmpty && made.checks.isEmpty)
        #expect(made.foreignKeys.map(\.columns) == [["a"]])
        #expect(made.indexes.map(\.name) == ["New One_pkey"])
        #expect(try await connection.run("select * from \"New One\"", rowLimit: 5).first?.rows == [["1", "1", "1", "new"]])
        await connection.close()
    }

    /// The designer's foreign keys: each made, changed and dropped, then read back.
    @Test func foreignKeysAreDesigned() async throws {
        let connection = try await freshDatabase("design_foreign_keys")
        _ = try await connection.run(
            """
            create table customers (id int primary key);
            create table "Bills" (shop int, number int, primary key (shop, number))
            """, rowLimit: 1)
        func table(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: "public", name: name) }
        func apply(_ design: TableDesign) async throws -> (TableDesign, [String: TableDescription.ForeignKey]) {
            let sql = try driver.script(for: design.draft()).sql
            // The first action offered is the one a key has already.
            if !sql.isEmpty { _ = try await connection.run(sql, rowLimit: 1) }
            let made = try await connection.describe(design.table)
            return (TableDesign(editing: design.table, made), Dictionary(uniqueKeysWithValues: made.foreignKeys.map { ($0.name, $0) }))
        }

        var new = TableDesign(creating: table("Orders"))
        let id = new.addColumn(.init(name: "id", type: "int"))
        new.setInKey(id, true)
        for name in ["parent", "customer", "shop", "number"] { new.addColumn(.init(name: name, type: "int")) }
        new.addForeignKey(.init(name: "to_self", columns: [1], reference: .itself([id]), onDelete: "SET NULL"))
        new.addForeignKey(
            .init(columns: [2], reference: .table(schema: "public", name: "customers", columns: ["id"])))
        var (design, keys) = try await apply(new)
        #expect(keys.count == 2)
        #expect(keys["to_self"]?.referencedColumns == ["id"] && keys["to_self"]?.onDelete == "SET NULL")
        let unnamed = try #require(design.foreignKeys.first { $0.value.name != "to_self" })
        #expect(unnamed.value.columns == [2])

        // Every action offered is taken and read back as it was picked.
        for action in driver.capabilities.foreignKeyActions {
            design[foreignKey: unnamed.id]?.onDelete = action
            design[foreignKey: unnamed.id]?.onUpdate = action
            (design, keys) = try await apply(design)
            let key = try #require(keys[unnamed.value.name])
            #expect(key.onDelete == action && key.onUpdate == action)
            #expect(design.foreignKeys.contains { $0.id == unnamed.id && $0.value.name == key.name })
        }

        // Renamed, moved to two columns of another table, beside renamed columns and a new key.
        design[1]?.name = "above"
        design[3]?.name = "store"
        let extra = design.addColumn(.init(name: "extra", type: "int"))
        design[foreignKey: unnamed.id] = .init(
            name: "To Bills", columns: [3, 4], reference: .table(schema: "public", name: "Bills", columns: ["shop", "number"]),
            onDelete: "CASCADE")
        design.addForeignKey(.init(name: "extra_up", columns: [extra], reference: .itself([id])))
        (design, keys) = try await apply(design)
        #expect(Set(keys.keys) == ["to_self", "To Bills", "extra_up"])
        #expect(keys["to_self"]?.columns == ["above"] && keys["to_self"]?.onDelete == "SET NULL")
        let bills = try #require(keys["To Bills"])
        #expect(bills.columns == ["store", "number"] && bills.referencedTable == "Bills")
        #expect(bills.referencedColumns == ["shop", "number"] && bills.onDelete == "CASCADE" && bills.onUpdate == "NO ACTION")

        for key in design.foreignKeys where key.value.name != "To Bills" { design.dropForeignKey(key.id) }
        (design, keys) = try await apply(design)
        #expect(Array(keys.keys) == ["To Bills"] && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        await connection.close()
    }

    /// The designer's unique and check constraints: each made, changed and
    /// dropped, then read back.
    @Test func constraintsAreDesigned() async throws {
        let connection = try await freshDatabase("designed_constraints")
        func apply(_ design: TableDesign) async throws -> TableDesign {
            _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
            return TableDesign(editing: design.table, try await connection.describe(design.table))
        }
        func id(_ name: String, _ design: TableDesign) throws -> Int {
            try #require(design.constraints.first { $0.value.name == name }).id
        }

        var new = TableDesign(creating: CatalogObject(kind: .table, schema: "public", name: "Items"))
        for name in ["code", "Shop", "price", "size"] { new.addColumn(.init(name: name, type: "int")) }
        new.addConstraint(.init(name: "one_code", columns: [1, 0]))
        new.addConstraint(.init(columns: [3]))
        new.addConstraint(.init(name: "priced", kind: .check, expression: "price > 0"))
        new.addConstraint(.init(kind: .check, expression: "size < 100"))
        var design = try await apply(new)
        #expect(design.constraints.count == 4 && !design.constraints.contains { $0.value.name.isEmpty })
        #expect(design[constraint: try id("one_code", design)]?.columns == [1, 0])
        #expect(design[constraint: try id("priced", design)]?.expression == "(price > 0)")
        let unnamed = try #require(design.constraints.first { $0.value.kind == .check && $0.value.name != "priced" }).id

        // A new name alone, new columns, a new expression, and a column renamed beside them.
        design[0]?.name = "number"
        design[constraint: try id("one_code", design)] = .init(name: "One Number", columns: [0, 2])
        design[constraint: try id("priced", design)]?.expression = "price > 5 and 'it''s' <> ''"
        design[constraint: unnamed]?.name = "Small"
        design = try await apply(design)
        #expect(design.constraints.count == 4)
        #expect(design[constraint: try id("One Number", design)]?.columns == [0, 2])
        #expect(design[constraint: try id("Small", design)]?.expression == "(size < 100)")
        #expect(design[constraint: try id("priced", design)]?.expression.contains("> 5") == true)
        await #expect(throws: DatabaseError.self) {
            try await connection.run("insert into \"Items\" (price) values (3)", rowLimit: 1)
        }

        // One moved off a dropped column stays; the other on it goes.
        design[constraint: try id("One Number", design)]?.columns = [2]
        design.dropConstraint(try id("Small", design))
        design.drop(3)
        design.addConstraint(.init(name: "pair", columns: [0, 1]))
        design = try await apply(design)
        #expect(Set(design.constraints.map(\.value.name)) == ["One Number", "priced", "pair"])
        for constraint in design.constraints { design.dropConstraint(constraint.id) }
        design = try await apply(design)
        #expect(design.constraints.isEmpty && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        await connection.close()
    }

    /// The designer's indexes: each made, changed and dropped, then read back.
    @Test func indexesAreDesigned() async throws {
        let connection = try await freshDatabase("designed_indexes")
        func apply(_ design: TableDesign) async throws -> TableDesign {
            _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
            return TableDesign(editing: design.table, try await connection.describe(design.table))
        }
        func id(_ name: String, _ design: TableDesign) throws -> Int {
            try #require(design.indexes.first { $0.value.name == name }).id
        }

        var new = TableDesign(creating: CatalogObject(kind: .table, schema: "public", name: "Items"))
        for name in ["code", "Shop", "price"] { new.addColumn(.init(name: name, type: "integer")) }
        new.addColumn(.init(name: "tags", type: "text[]"))
        new.addIndex(.init(name: "by_shop", parts: [.init(.column(1)), .init(.column(0), isDescending: true)]))
        new.addIndex(.init(parts: [.init(.column(2))]))
        new.addIndex(.init(name: "by_tag", parts: [.init(.column(3))], method: "gin"))
        var design = try await apply(new)
        #expect(design.indexes.count == 3 && !design.indexes.contains { $0.value.name.isEmpty })
        #expect(design[index: try id("by_shop", design)] == new[index: 0])
        #expect(design[index: try id("by_tag", design)] == new[index: 2])
        let unnamed = try #require(design.indexes.first { $0.value.parts == [.init(.column(2))] }).id

        // Another order, unique, another method, a new name alone, and a column renamed beside them.
        design[0]?.name = "number"
        let shop = TableDesign.Index.Value(
            name: "One Shop", parts: [.init(.column(0)), .init(.column(1), isDescending: true)], isUnique: true)
        design[index: try id("by_shop", design)] = shop
        design[index: unnamed]?.method = "brin"
        design[index: try id("by_tag", design)]?.name = "Tagged"
        #expect(try driver.script(for: design.draft()).sql.contains("ALTER INDEX public.by_tag RENAME TO \"Tagged\""))
        design = try await apply(design)
        #expect(try design.indexes.count == 3 && design[index: try id("One Shop", design)] == shop)
        #expect(design[index: try id("Tagged", design)]?.method == "gin")
        #expect(design.indexes.contains { $0.value.method == "brin" && $0.value.parts == [.init(.column(2))] })

        // What the designer does not change is kept when the index is made anew.
        _ = try await connection.run(
            "create index partly on \"Items\" (price, (number + 1)) include (\"Shop\") where price > 3", rowLimit: 1)
        design = TableDesign(editing: design.table, try await connection.describe(design.table))
        design[1]?.name = "store"
        design[index: try id("partly", design)]?.parts.reverse()
        design = try await apply(design)
        let some = try #require(design.indexes.first { $0.value.name == "partly" })
        #expect(some.included == [1] && some.original?.predicate == "(price > 3)" && some.value.parts.last == .init(.column(2)))
        #expect(some.value.parts.count == 2)

        // Every method on offer is one the server has.
        let methods = try await connection.run("select amname from pg_am where amtype = 'i'", rowLimit: 100)
        let known = Set(methods.flatMap(\.rows).compactMap { $0.first.flatMap { $0 } })
        #expect(known.isSuperset(of: driver.capabilities.indexMethods))

        // One moved off a dropped column stays; the other on it goes.
        design[index: try id("One Shop", design)]?.parts = [.init(.column(0))]
        design.drop(1)
        design.dropIndex(try id("Tagged", design))
        design = try await apply(design)
        #expect(try design.indexes.count == 2 && design[index: try id("One Shop", design)]?.parts == [.init(.column(0))])
        for index in design.indexes { design.dropIndex(index.id) }
        design = try await apply(design)
        #expect(design.indexes.isEmpty && !design.isEdited)
        await connection.close()
    }

    /// A collation picked from the list is read back as the one picked.
    @Test func aCollationIsPickedFromTheServers() async throws {
        let connection = try await freshDatabase("design_collations")
        _ = try await connection.run(
            "create schema \"Odd one\"; create collation \"Odd one\".\"My C\" from \"C\"; create table t (a int)", rowLimit: 1)
        let choices = try await connection.columnChoices()
        #expect(choices.collations.first { $0.name == "C" }?.sql == "pg_catalog.\"C\"")
        #expect(choices.collations.first { $0.name == "Odd one.My C" }?.sql == "\"Odd one\".\"My C\"")
        #expect(!choices.collations.contains { $0.name == "default" })
        #expect(Set(choices.collations.map(\.name)).count == choices.collations.count)
        let table = CatalogObject(kind: .table, schema: "public", name: "t")
        var design = TableDesign(editing: table, try await connection.describe(table))
        let picked = Array(choices.collations.prefix(40)) + choices.collations.suffix(5)
        for (index, collation) in picked.enumerated() {
            design.addColumn(.init(name: "c\(index)", type: "text", collation: collation.sql))
        }
        _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
        #expect(try await connection.describe(table).columns.dropFirst().map(\.collation) == picked.map(\.sql))
        // What is offered on this server works on it, and only that.
        let works = (try? await connection.run("create table v (a int, b int generated always as (a) virtual)", rowLimit: 1)) != nil
        #expect(choices.computesOnRead == works)
        await connection.close()
    }

    /// The designer's grid takes a type apart, and writes it from the parts.
    @Test func aTypeTakenApartIsStillItself() async throws {
        let connection = try await freshDatabase("design_type_parts")
        let types = [
            "varchar(20)", "varchar", "char(3)", "bpchar", "\"char\"", "numeric(10,2)", "numeric(5)", "numeric", "numeric(3,-2)",
            "timestamp(3)", "timestamptz(6)", "timestamptz", "timetz(2)", "time", "interval(3)", "interval day to second(3)",
            "interval year", "bit(4)", "varbit(9)", "varchar(7)[]", "timestamptz(2)[]", "int4[][]", "float8", "float4", "bool",
            "int2", "int8", "uuid", "jsonb", "name", "text",
        ]
        let made = { (name: String, types: [String]) in
            _ = try await connection.run(
                "create table \(name) (" + types.enumerated().map { "c\($0) \($1)" }.joined(separator: ", ") + ")", rowLimit: 1)
            return try await connection.describe(CatalogObject(kind: .table, schema: "public", name: name)).columns.map(\.type)
        }
        let first = try await made("first", types)
        let again = first.map { driver.capabilities.parts(of: $0).type }
        #expect(again == first)
        #expect(try await made("again", again) == first, "\(again)")
        // As the grid writes a name it completed.
        let offered = driver.capabilities.columnTypes + (driver.capabilities.otherColumnTypes + driver.capabilities.typeAliases.keys)
            .map { driver.capabilities.parts(ColumnTypeParts(name: ""), renamed: $0).type }
        #expect(try await made("offered", offered).count == offered.count)
        await connection.close()
    }

    /// Every way to drop a column of a key of several.
    @Test func aColumnOfAKeyOfSeveralIsDropped() async throws {
        let connection = try await freshDatabase("design_keys")
        let table = CatalogObject(kind: .table, schema: "public", name: "t")
        func remade() async throws -> TableDesign {
            _ = try await connection.run(
                """
                drop table if exists t;
                create table t (a int, b int, c int, d int, primary key (a, b), constraint c_d unique (c, d), constraint to_self foreign key (c, d) references t (a, b) not valid);
                insert into t (a, b, c, d) values (1, 2, 1, 2)
                """, rowLimit: 1)
            return TableDesign(editing: table, try await connection.describe(table))
        }
        func apply(_ design: TableDesign) async throws -> TableDescription {
            _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
            return try await connection.describe(table)
        }

        // Dropped, with nothing said of the key: that goes whole.
        var design = try await remade()
        #expect(design.key == [0, 1])
        design.drop(1)
        var made = try await apply(design)
        #expect(made.primaryKey == nil && made.columns.map(\.name) == ["a", "c", "d"])

        // Taken out of the key first, and the other way around.
        design = try await remade()
        design.setInKey(1, false)
        design.drop(1)
        made = try await apply(design)
        #expect(made.primaryKey?.columns == ["a"] && made.columns.count == 3)
        design = try await remade()
        design.drop(0)
        design.setInKey(1, true)
        design[1]?.name = "a"
        made = try await apply(design)
        #expect(made.primaryKey?.columns == ["a"] && made.columns.map(\.name) == ["a", "c", "d"])

        // The unique constraint and the foreign key of two columns go whole.
        design = try await remade()
        #expect(!design.isEdited)
        design.drop(3)
        #expect(design.warnings.contains("The unique constraint c_d is dropped with its column."))
        #expect(design.warnings.contains("The foreign key to_self is dropped with its column."))
        made = try await apply(design)
        #expect(made.uniqueConstraints.isEmpty && made.foreignKeys.isEmpty && made.primaryKey?.columns == ["a", "b"])

        // A column the key only includes.
        for picksAgain in [false, true] {
            _ = try await connection.run(
                "drop table t; create table t (a int, b int, c int, constraint k primary key (a, b) include (c))", rowLimit: 1)
            design = TableDesign(editing: table, try await connection.describe(table))
            design.drop(2)
            #expect(design.key.isEmpty)
            if picksAgain {
                design.setInKey(0, true)
                design.setInKey(1, true)
            }
            made = try await apply(design)
            #expect(made.primaryKey?.columns == (picksAgain ? ["a", "b"] : nil) && made.columns.count == 2)
        }
        await connection.close()
    }

    private func shop(_ name: String) async throws -> any DatabaseConnection {
        let connection = try await freshDatabase(name)
        _ = try await connection.run(Self.shopNeeds + Self.shopTable, rowLimit: 1)
        return connection
    }

    @Test func aDesignedTableIsMade() async throws {
        let connection = try await freshDatabase("design_new")
        _ = try await connection.run(
            Self.shopNeeds + "create function shop.touch() returns trigger language plpgsql as $$ begin return new; end $$",
            rowLimit: 1)
        var draft = TableDraft(creating: CatalogObject(kind: .table, schema: "shop", name: "New One"))
        draft.columns = [
            .init(.init(name: "id", type: "bigint", isNullable: false, generation: .identity(always: true))),
            .init(
                .init(
                    name: "select", type: "text", isNullable: false, defaultValue: "'x'::text", collation: "pg_catalog.\"C\"",
                    comment: "it's")),
            .init(.init(name: "region", type: "integer")), .init(.init(name: "customer", type: "integer")),
            .init(.init(name: "twice", type: "integer", generation: .expression("(region * 2)", isStored: true))),
        ]
        draft.primaryKey = .init(.init(name: "new_key", columns: ["id"], comment: "the key"))
        draft.uniqueConstraints = [.init(.init(name: "new_unique", columns: ["region", "select"]))]
        draft.checks = [.init(.init(name: "new_check", expression: "(region > 0)"))]
        draft.foreignKeys = [
            .init(
                .init(
                    name: "new_foreign", columns: ["region", "customer"], referencedSchema: "shop", referencedTable: "customers",
                    referencedColumns: ["region", "id"], onDelete: "CASCADE", onUpdate: "RESTRICT"))
        ]
        draft.indexes = [
            .init(
                .init(
                    name: "New Index",
                    parts: [.init(.expression("lower(\"select\")")), .init(.column("region"), isDescending: true)],
                    includedColumns: ["customer"], isUnique: true, method: "btree", predicate: "(region > 5)",
                    comment: "an index"))
        ]
        draft.triggers = [
            .init(
                .init(
                    name: "touched",
                    definition: "CREATE TRIGGER touched BEFORE INSERT ON shop.\"New One\" FOR EACH ROW EXECUTE FUNCTION shop.touch()",
                    isEnabled: false,
                    function: CatalogObject(kind: .function, schema: "shop", name: "touch", signature: ""), comment: "a trigger"))
        ]
        draft.comment = #"what's \ new"#
        draft.options = [.init(id: "tablespace", label: "Tablespace", value: "pg_default")]
        let script = try driver.script(for: draft)
        _ = try await connection.run(script.sql, rowLimit: 1)
        let made = try await connection.describe(draft.table)
        #expect(Shape(made) == Shape(draft), "\(script.sql)")
        await connection.close()
    }

    @Test func columnsAreAddedDroppedAndRenamed() async throws {
        let connection = try await shop("design_columns")
        _ = try await connection.run("insert into shop.\"Order Lines\" (\"select\", price) values ('a', 2)", rowLimit: 1)
        let sql = try await apply(on: connection) { draft in
            draft.columns.removeAll { ["later", "total"].contains($0.value.name) }
            draft.checks.removeAll { $0.value.name == "unchecked" }
            draft.columns.append(.init(.init(name: "Added", type: "integer", isNullable: false, defaultValue: "4", comment: "new")))
            // Two names that trade places, in the foreign key and out of it.
            let region = try #require(draft.columns.firstIndex { $0.value.name == "region" })
            let customer = try #require(draft.columns.firstIndex { $0.value.name == "customer" })
            draft.renameColumn(at: region, to: "between")
            draft.renameColumn(at: customer, to: "region")
            draft.renameColumn(at: region, to: "customer")
        }
        #expect(!sql.contains("DROP CONSTRAINT to_customer"))
        #expect(try await connection.run("select \"Added\" from shop.\"Order Lines\"", rowLimit: 1).first?.rows == [["4"]])
        await connection.close()
    }

    @Test func columnsAreChanged() async throws {
        let connection = try await freshDatabase("design_types")
        _ = try await connection.run(
            """
            create type mood as enum ('ok', 'bad'); create type feeling as enum ('ok', 'bad');
            create table things (
              id int not null, code text default '7' not null, flag int default 1, mood mood default 'ok', size int default 3,
              name varchar(40) default 'x', tags text[], half int, twice int generated always as (half * 2) stored,
              plain int generated always as (half + 1) stored, number int not null generated always as identity, note text);
            comment on column things.note is 'old';
            insert into things (id, code, half, name, tags) values (41, '12', 4, 'long name', '{1,2}')
            """, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "public", name: "things")
        let sql = try await apply(to: table, on: connection) { draft in
            func change(_ name: String, _ edit: (inout TableDescription.Column) -> Void) {
                for place in draft.columns.indices where draft.columns[place].original?.name == name {
                    edit(&draft.columns[place].value)
                }
            }
            change("id") { $0.generation = .identity(always: false); $0.type = "bigint" }
            change("code") { $0.type = "integer"; $0.defaultValue = "8"; $0.isNullable = true }
            change("flag") { $0.type = "boolean"; $0.defaultValue = "true" }
            change("mood") { $0.type = "public.feeling"; $0.defaultValue = nil }
            change("size") { $0.type = "bigint"; $0.isNullable = false; $0.defaultValue = "5"; $0.comment = "how big" }
            change("name") { $0.collation = "pg_catalog.\"C\"" ; $0.defaultValue = nil }
            change("tags") { $0.type = "integer[]" }
            change("twice") { $0.generation = .expression("(half * 3)", isStored: true) }
            change("plain") { $0.generation = nil }
            change("number") { $0.generation = nil }
            change("note") { $0.comment = nil }
        }
        // Only where it must be told: a cast that is written out cuts short what does not fit.
        #expect(sql.contains("ALTER COLUMN code TYPE integer USING code::integer"))
        #expect(sql.contains("USING mood::text::public.feeling"))
        #expect(sql.contains("ALTER COLUMN size TYPE bigint,") || sql.contains("ALTER COLUMN size TYPE bigint;"))
        let rows = try await connection.run("select id, code, flag, mood, tags, twice, plain from things", rowLimit: 2)
        #expect(rows.first?.rows == [["41", "12", "t", "ok", "{1,2}", "12", "5"]])
        // The identity counts on from the rows there are.
        let next = try await connection.run("insert into things (number, size) values (1, 1) returning id", rowLimit: 1)
        #expect(next.first?.rows == [["42"]])

        var draft = TableDraft(editing: table, try await connection.describe(table))
        let name = try #require(draft.columns.firstIndex { $0.value.name == "name" })
        draft.columns[name].value.type = "character varying(3)"
        await #expect(throws: DatabaseError.self) { try await connection.run(try driver.script(for: draft).sql, rowLimit: 1) }
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await connection.run("select name from things where id = 41", rowLimit: 1).first?.rows == [["long name"]])
        await connection.close()
    }

    /// What a definition says and the description does not is kept.
    @Test func constraintsAreAddedDroppedAndChanged() async throws {
        let connection = try await shop("design_constraints")
        var sql = try await apply(on: connection) { draft in
            draft.primaryKey?.value.columns = ["id", "serial_no"]
            draft.uniqueConstraints[0].value.columns = ["region", "note", "customer"]
            draft.uniqueConstraints[0].value.comment = "one of each"
            draft.checks[0].value.expression = "(price > (1)::numeric)"
            draft.checks[1].value.name = "Later"
            draft.foreignKeys[0].value.onDelete = "RESTRICT"
        }
        #expect(sql.contains("PRIMARY KEY (id, serial_no) INCLUDE (price)"))
        #expect(sql.contains("UNIQUE NULLS NOT DISTINCT (region, note, customer) DEFERRABLE INITIALLY DEFERRED"))
        #expect(sql.contains("RENAME CONSTRAINT unchecked TO \"Later\""))
        // The key made anew says again what was said of it.
        #expect(sql.contains("COMMENT ON CONSTRAINT to_customer ON shop.\"Order Lines\" IS 'a key'"))

        sql = try await apply(on: connection) { draft in
            draft.checks[0].value.expression = "(later < 5)"
            draft.foreignKeys = [
                .init(
                    .init(
                        name: "to_self", columns: ["parent"], referencedSchema: "shop", referencedTable: "Order Lines",
                        referencedColumns: ["later"], onDelete: "SET NULL"))
            ]
            draft.columns.append(.init(.init(name: "parent", type: "integer")))
            draft.primaryKey = nil
            draft.uniqueConstraints = [.init(.init(name: "by_later", columns: ["later"]))]
            draft.indexes.removeAll { $0.value.name == "no_overlap" }
        }
        #expect(sql.contains("CHECK ((later < 5)) NOT VALID"))
        #expect(sql.contains("DROP CONSTRAINT no_overlap"))

        // Without a name the server gives one.
        var draft = TableDraft(editing: Self.orders, try await connection.describe(Self.orders))
        draft.primaryKey = .init(.init(name: "", columns: ["id"]))
        _ = try await connection.run(try driver.script(for: draft).sql, rowLimit: 1)
        #expect(try await connection.describe(Self.orders).primaryKey?.name == "Order Lines_pkey")
        await connection.close()
    }

    @Test func foreignKeysKeepWhatIsNotSaidOfThem() async throws {
        let connection = try await freshDatabase("design_foreign")
        _ = try await connection.run(
            """
            create table goals (a int, "B" int, primary key (a, "B"));
            create table sources (x int, "Y" int);
            alter table sources add constraint k foreign key (x, "Y") references goals match full
              on update cascade on delete set null ("Y") deferrable initially deferred not valid
            """, rowLimit: 1)
        let sql = try await apply(to: CatalogObject(kind: .table, schema: "public", name: "sources"), on: connection) { draft in
            draft.renameColumn(at: 1, to: "z")
            draft.foreignKeys[0].value.onUpdate = "RESTRICT"
        }
        #expect(
            sql.contains(
                "FOREIGN KEY (x, z) REFERENCES public.goals(a, \"B\") MATCH FULL ON UPDATE RESTRICT ON DELETE SET NULL (z) DEFERRABLE INITIALLY DEFERRED NOT VALID"
            ), "\(sql)")
        await connection.close()
    }

    @Test func indexesAreAddedDroppedAndChanged() async throws {
        let connection = try await shop("design_indexes")
        _ = try await connection.run(
            """
            create unique index special on shop."Order Lines"
              ("select" collate "POSIX" text_pattern_ops desc nulls last, customer nulls first) nulls not distinct
              with (fillfactor = 60) where "select" <> 'a, (b'
            """, rowLimit: 1)
        let sql = try await apply(on: connection) { draft in
            let special = try #require(draft.indexes.firstIndex { $0.value.name == "special" })
            draft.renameColumn(at: 2, to: "Chosen")
            draft.indexes[special].value.parts.append(.init(.column("later"), isDescending: true))
            draft.indexes[special].value.predicate = "(\"Chosen\" <> 'c'::text)"
            draft.indexes[special].value.includedColumns = ["price"]
            let mood = try #require(draft.indexes.firstIndex { $0.value.name == "by_mood" })
            draft.indexes[mood].value.parts[0].isDescending = true
            draft.indexes[mood].value.name = "By Mood"
            draft.indexes.removeAll { $0.value.name == "Order Lines_region_idx" }
            draft.indexes.append(.init(.init(name: "by_during", parts: [.init(.column("during"))], method: "gist")))
        }
        #expect(
            sql.contains(
                "(\"Chosen\" COLLATE \"POSIX\" text_pattern_ops DESC NULLS LAST, customer NULLS FIRST, later DESC) INCLUDE (price) NULLS NOT DISTINCT WITH (fillfactor='60') WHERE"
            ), "\(sql)")
        #expect(sql.contains("COMMENT ON INDEX shop.\"By Mood\" IS 'an index'"))

        let renamed = try await apply(on: connection) { draft in
            let place = try #require(draft.indexes.firstIndex { $0.value.name == "by_during" })
            draft.indexes[place].value.name = "when"
            draft.indexes[place].value.comment = "said"
        }
        #expect(renamed.contains("ALTER INDEX shop.by_during RENAME TO \"when\"") && !renamed.contains("DROP INDEX"))
        await connection.close()
    }

    /// The designer's triggers, comment and options: each made, changed and
    /// dropped, then read back.
    @Test func triggersTheCommentAndOptionsAreDesigned() async throws {
        let connection = try await freshDatabase("designed_triggers")
        func apply(_ design: TableDesign) async throws -> TableDesign {
            _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
            return TableDesign(editing: design.table, try await connection.describe(design.table))
        }
        func notes() async throws -> [String?] {
            _ = try await connection.run(#"insert into "Items" (code) values (1)"#, rowLimit: 1)
            let rows = try await connection.run(#"select note from "Items" order by ctid"#, rowLimit: 100).first?.rows ?? []
            return rows.map { $0[0] }
        }

        var new = TableDesign(creating: CatalogObject(kind: .table, schema: "public", name: "Items"))
        new.addColumn(.init(name: "code", type: "int"))
        new.addColumn(.init(name: "note", type: "text"))
        new.comment = "what's sold"
        new.addTrigger(
            .init(
                name: "Touch It",
                definition: #"CREATE TRIGGER "Touch It" BEFORE INSERT ON public."Items" FOR EACH ROW EXECUTE FUNCTION public.touch();"#,
                function: "CREATE OR REPLACE FUNCTION public.touch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.note := 'a;b'; RETURN NEW; END; $$;",
                isEnabled: false, comment: "a trigger"))
        var design = try await apply(new)
        #expect(design.comment == "what's sold" && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        let made = try #require(design[trigger: 0])
        #expect(made.name == "Touch It" && !made.isEnabled && made.comment == "a trigger")
        #expect(made.function.hasPrefix("CREATE OR REPLACE FUNCTION public.touch()") && made.function.contains("'a;b'"))
        #expect(driver.dialect.triggerName(in: made.definition) == "Touch It")
        #expect(try await notes() == [nil])

        // The function alone: the trigger stays as it is, and is only switched on.
        design[trigger: 0]?.function = made.function.replacingOccurrences(of: "'a;b'", with: "'c'")
        design[trigger: 0]?.isEnabled = true
        let script = try driver.script(for: design.draft())
        #expect(script.statements.count == 2 && script.statements[0].hasPrefix("CREATE OR REPLACE FUNCTION public.touch()"))
        #expect(script.statements[1] == #"ALTER TABLE public."Items" ENABLE TRIGGER "Touch It""#)
        design = try await apply(design)
        #expect(!design.isEdited && design[trigger: 0]?.isEnabled == true)
        #expect(try await notes() == [nil, "c"])

        // Another table's trigger runs the function too: editing it here says so first.
        #expect(design.warnings.isEmpty && design.original?.triggers[0].functionUsers == [])
        _ = try await connection.run(
            """
            create table "Other One" (code int);
            create trigger also before insert on "Other One" for each row execute function public.touch()
            """, rowLimit: 1)
        design = TableDesign(editing: design.table, try await connection.describe(design.table))
        #expect(design.original?.triggers[0].functionUsers == [#"also on public."Other One""#])
        #expect(design.warnings.isEmpty)
        design[trigger: 0]?.function += "\n-- edited"
        #expect(
            design.warnings == [
                #"The function public.touch() also runs another trigger, which changes with it: also on public."Other One"."#
            ])
        design = TableDesign(editing: design.table, try #require(design.original))

        // A new name in its statement makes it anew, with the comment it had.
        design[trigger: 0]?.name = "later"
        let before = try #require(design[trigger: 0]).definition
        design[trigger: 0]?.definition = driver.dialect.triggerStatement(before, named: "later")
        design.comment = ""
        let renamed = try driver.script(for: design.draft()).sql
        #expect(renamed.contains(#"DROP TRIGGER "Touch It" ON public."Items""#) && !renamed.contains("FUNCTION public.touch() RETURNS"))
        #expect(renamed.contains("COMMENT ON TRIGGER later ON public.\"Items\" IS 'a trigger'"))
        design = try await apply(design)
        #expect(design.triggers.map(\.value.name) == ["later"] && design[trigger: 0]?.comment == "a trigger")
        #expect(design.comment.isEmpty && !design.isEdited)

        // What the server has for a table's options, and what this one has of them.
        let options = try await connection.columnChoices().tableOptions
        #expect(options.map(\.id) == ["tablespace"] && options[0].values.map(\.name) == ["pg_default"])
        #expect(design.options == [.init(id: "tablespace", label: "Tablespace", value: "pg_default")])

        design.dropTrigger(0)
        design = try await apply(design)
        #expect(design.triggers.isEmpty && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        await connection.close()
    }

    @Test func triggersCommentsAndTheTablespaceAreChanged() async throws {
        let connection = try await shop("design_triggers")
        let sql = try await apply(on: connection) { draft in
            draft.triggers[0].value.definition = draft.triggers[0].value.definition.replacingOccurrences(
                of: "INSERT OR UPDATE OF note", with: "INSERT")
            draft.triggers[0].value.isEnabled = false
            draft.triggers[1].value.isEnabled = true
            draft.triggers[1].value.comment = "last"
            draft.comment = nil
        }
        #expect(sql.contains("COMMENT ON TRIGGER \"Touch It\" ON shop.\"Order Lines\" IS 'a trigger'"))
        #expect(sql.contains("COMMENT ON TABLE shop.\"Order Lines\" IS NULL"))
        try await apply(on: connection) { $0.triggers.removeFirst() }

        // Its definition then says the new name, which the draft's does not.
        var renamed = TableDraft(editing: Self.orders, try await connection.describe(Self.orders))
        renamed.triggers[0].value.name = "touch_later"
        let script = try driver.script(for: renamed)
        #expect(script.statements == ["ALTER TRIGGER touch_again ON shop.\"Order Lines\" RENAME TO touch_later"])
        _ = try await connection.run(script.sql, rowLimit: 1)
        #expect(try await connection.describe(Self.orders).triggers.map(\.name) == ["touch_later"])

        // A tablespace needs a directory of its own, so this one is only read.
        var draft = TableDraft(editing: Self.orders, try await connection.describe(Self.orders))
        draft.options[0].value = "Fast Disk"
        #expect(try driver.script(for: draft).statements == ["ALTER TABLE shop.\"Order Lines\" SET TABLESPACE \"Fast Disk\""])
        await connection.close()
    }

    /// One that fails leaves nothing done.
    @Test func aScriptThatFailsChangesNothing() async throws {
        let connection = try await shop("design_failure")
        let before = try await connection.describe(Self.orders)
        var draft = TableDraft(editing: Self.orders, before)
        draft.comment = "changed"
        draft.columns.append(.init(.init(name: "fine", type: "integer")))
        draft.columns.append(.init(.init(name: "wrong", type: "no_such_type")))
        await #expect(throws: DatabaseError.self) { try await connection.run(try driver.script(for: draft).sql, rowLimit: 1) }
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await connection.describe(Self.orders) == before)
        await connection.close()
    }

    @Test func whatPostgresCannotDoIsRefused() async throws {
        let table = CatalogObject(kind: .table, name: "t")
        func refused(_ change: (inout TableDraft) -> Void) {
            var draft = TableDraft(editing: table, TableDescription(columns: [.init(name: "a", type: "integer")]))
            change(&draft)
            #expect(throws: DatabaseError.self) { try driver.script(for: draft) }
        }
        refused { $0.columns[0].value.generation = .autoIncrement }
        refused { $0.columns[0].value.onUpdate = "now()" }
        refused { $0.columns[0].value.generation = .expression("1", isStored: true) }
        refused { $0.indexes = [.init(.init(name: "i", parts: [.init(.column("a"), prefixLength: 3)], method: "btree"))] }
        refused { $0.options = [.init(id: "engine", label: "Engine", value: "InnoDB")] }
        #expect(throws: DatabaseError.self) {
            try driver.script(for: TableDraft(creating: CatalogObject(kind: .view, name: "v")))
        }
    }

    @Test func aLongNewNameIsRefusedAndNotCutShort() throws {
        let table = CatalogObject(kind: .foreignTable, schema: "shop", name: "Far")
        #expect(try driver.statement(renaming: table, to: "near by") == #"ALTER FOREIGN TABLE shop."Far" RENAME TO "near by""#)
        _ = try driver.statement(renaming: table, to: String(repeating: "a", count: 63))
        #expect(throws: DatabaseError.self) { try driver.statement(renaming: table, to: String(repeating: "é", count: 32)) }
    }

    @Test func itSaysWhatItsStatementsCanDo() {
        #expect(driver.capabilities.truncateOptions == [.restartIdentity, .cascade])
        #expect(driver.capabilities.dropOptions == [.cascade])
        #expect(driver.capabilities.hasTransactionalDDL)
    }
}

/// What a query tab may write to disk. Needs no server.
struct PostgresSavableSettingsTests {
    private func saved(_ values: [String: String]) -> [String: String] {
        PostgresDriver().savable(ConnectionSettings(values)).values
    }

    @Test func dropsThePasswordField() {
        #expect(saved(["host": "db", "password": "secret"]) == ["host": "db"])
        #expect(saved(["ssh-host": "jump", "ssh-password": "a", "ssh-passphrase": "b"]) == ["ssh-host": "jump"])
    }

    @Test func takesThePasswordOutOfAURL() {
        #expect(saved(["url": "postgresql://me:secret@db:5432/app"]) == ["url": "postgresql://me@db:5432/app"])
        #expect(saved(["url": "postgres://me:p%40ss@db/app?sslmode=require&password=secret"])
            == ["url": "postgres://me@db/app?sslmode=require"])
        #expect(saved(["url": "postgresql://db/app?password=secret"]) == ["url": "postgresql://db/app"])
        #expect(saved(["url": "postgresql://me@db/app"]) == ["url": "postgresql://me@db/app"])
    }

    @Test func takesThePasswordOutOfAConnectionString() {
        #expect(saved(["url": #"host=db password='it\'s a secret' user=me"#]) == ["url": "host=db user=me"])
        #expect(saved(["url": "host=db password = secret"]) == ["url": "host=db"])
        #expect(saved(["url": "app"]) == ["url": "app"])
    }
}


private actor Batches {
    var sizes: [Int] = []
    var names: [String] = []
    var rows: [[String?]] = []

    func add(_ names: [String], _ rows: [[String?]]) {
        sizes.append(rows.count)
        self.names = names
        self.rows += rows
    }
}
/// What a description says apart from the database's own words, in an order
/// that does not depend on how it came to be.
private struct Shape: Equatable {
    var description: TableDescription

    init(_ table: TableDescription) {
        description = table
        description.primaryKey?.definition = nil
        for place in table.uniqueConstraints.indices { description.uniqueConstraints[place].definition = nil }
        for place in table.checks.indices { description.checks[place].definition = nil }
        for place in table.foreignKeys.indices { description.foreignKeys[place].definition = nil }
        // A key's index is told by the key.
        description.indexes = table.indexes.filter { $0.constraint == nil }.map { index in
            var index = index
            index.definition = nil
            return index
        }
        // A trigger's function is read with it, whether or not the draft wrote it.
        for place in table.triggers.indices {
            description.triggers[place].functionDefinition = nil
            description.triggers[place].functionUsers = []
        }
        description.uniqueConstraints.sort { $0.name < $1.name }
        description.checks.sort { $0.name < $1.name }
        description.foreignKeys.sort { $0.name < $1.name }
        description.indexes.sort { $0.name < $1.name }
    }

    /// What a draft asks for.
    init(_ draft: TableDraft) {
        self.init(
            TableDescription(
                columns: draft.columns.map(\.value), primaryKey: draft.primaryKey?.value,
                uniqueConstraints: draft.uniqueConstraints.map(\.value), checks: draft.checks.map(\.value),
                foreignKeys: draft.foreignKeys.map(\.value), indexes: draft.indexes.map(\.value),
                triggers: draft.triggers.map(\.value), comment: draft.comment, options: draft.options))
    }
}

/// When a catalog read is tried again.
@Suite struct ReadingAgainTests {
    private func read(failing times: Int, code: String?, canRead: Bool = true) -> (result: Result<Int, any Error>, reads: Int) {
        var reads = 0
        let result = Result {
            try PostgresConnection.readingAgain(tries: 5, if: { canRead }) {
                reads += 1
                if reads <= times { throw DatabaseError(kind: .query, message: "no", code: code) }
                return reads
            }
        }
        return (result, reads)
    }

    @Test(arguments: ["XX000", "22P03"]) func whatWasDroppedMeanwhileIsReadAgain(code: String) throws {
        #expect(try read(failing: 2, code: code).result.get() == 3)
        let stays = read(failing: .max, code: code)
        #expect(stays.reads == 5)
        #expect(throws: DatabaseError.self) { try stays.result.get() }
    }

    @Test(arguments: ["57014", "42501", nil]) func otherErrorsAreThrownAtOnce(code: String?) {
        #expect(read(failing: 1, code: code).reads == 1)
    }

    @Test func aFailedTransactionIsNotReadInAgain() {
        #expect(read(failing: 1, code: "XX000", canRead: false).reads == 1)
    }
}

/// Renaming a table on a server.
@Suite(.enabled(if: TestServer.shared != nil))
struct PostgresRenameTests {
    @Test func aTableIsRenamedWhereItIsOrKeepsItsName() async throws {
        let driver = PostgresDriver()
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        let schema: String? = "rename_here"
        func run(_ sql: String) async throws { _ = try await connection.run(sql, rowLimit: 1) }
        for sql in [
            "drop schema if exists rename_here cascade", "create schema rename_here",
            #"create table rename_here."Old Name" (a int)"#, "create table rename_here.taken (a int)",
        ] { try await run(sql) }
        func isThere(_ name: String) async throws -> Bool {
            try await !connection.describe(CatalogObject(kind: .table, schema: schema, name: name)).columns.isEmpty
        }
        let old = CatalogObject(kind: .table, schema: schema, name: "Old Name")
        try await run(try driver.statement(renaming: old, to: "New \"Name"))
        #expect(try await isThere("New \"Name"))
        let renamed = CatalogObject(kind: .table, schema: schema, name: "New \"Name")
        let taken = try driver.statement(renaming: renamed, to: "taken")
        await #expect(throws: DatabaseError.self) { try await run(taken) }
        #expect(try await isThere("New \"Name"))
        for sql in ["drop schema rename_here cascade"] { try await run(sql) }
        await connection.close()
    }
}
