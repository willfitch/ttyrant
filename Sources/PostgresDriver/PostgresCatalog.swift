import CLibPQ
import DatabaseDriver
import Foundation

/// What a database's tables, views and routines are made of, from
/// `pg_catalog`, and the statements that make them.
extension PostgresConnection {
    func describe(_ table: CatalogObject) async throws -> TableDescription {
        try await reading {
            try self.withFullNames(find: { try self.relation(table) }) { try self.parts(of: $0).description }
        }
    }

    /// The collations that work in this database, but for the default, which
    /// is what a column with none has. Each is written as `describe` does.
    func columnChoices() async throws -> ColumnChoices {
        let sql = """
            select case when n.nspname = 'pg_catalog' then l.collname else n.nspname || '.' || l.collname end,
                   pg_catalog.quote_ident(n.nspname) || '.' || pg_catalog.quote_ident(l.collname)
            from pg_catalog.pg_collation l join pg_catalog.pg_namespace n on n.oid = l.collnamespace
            where l.collname <> 'default'
              and l.collencoding in (-1, (select encoding from pg_catalog.pg_database
                                          where datname = pg_catalog.current_database()))
            order by 1, 2
            """
        let rows = try await onQueue { try self.runBlocking(sql, rowLimit: .max).first?.rows ?? [] }
        // Not `pg_global`, which holds only what every database shares.
        let tablespaces = try? await onQueue {
            try self.runBlocking(
                "select spcname from pg_catalog.pg_tablespace where spcname <> 'pg_global' order by 1", rowLimit: .max
            ).first?.rows.compactMap { $0[0] } ?? []
        }
        return ColumnChoices(
            collations: rows.compactMap { row in
                guard let name = row[0], let sql = row[1] else { return nil }
                return .init(name: name, sql: sql)
            },
            computesOnRead: serverVersion >= 180000,
            tableOptions: [.init(id: "tablespace", label: "Tablespace", values: (tablespaces ?? []).map { .init($0) })])
    }

    /// A table comes with the sequences its columns own and the functions
    /// its triggers run, without which it could not be made, and with its row
    /// security, without which it would show more than it should. What else
    /// it refers to (its schema, types, other tables, the roles its policies
    /// name) must be there. Not written: owners, privileges, extended
    /// statistics, rules, replica identity, a column's storage and
    /// statistics settings, and the type a typed table is of.
    func ddl(for object: CatalogObject) async throws -> String {
        try await reading {
            if object.kind.isRoutine {
                return try self.withFullNames(find: {
                    var routine = object
                    if routine.schema == nil {
                        routine.schema = try self.rows("select pg_catalog.current_schema()").first?[0]
                    }
                    return routine
                }) { try self.routineDDL($0) }
            }
            return try self.withFullNames(find: { try self.relation(object) }) { relation in
                let parts = try self.parts(of: relation)
                switch parts.kind {
                case "v", "m": return try self.viewDDL(parts)
                default: return try self.tableDDL(parts)
                }
            }
        }
    }

    /// Without a view's triggers and comments: they stay when it is replaced.
    /// A materialized view is made again, so all it has comes along.
    func viewDefinition(of object: CatalogObject) async throws -> ViewDefinition {
        try await reading {
            try self.withFullNames(find: { try self.relation(object) }) { relation in
                let parts = try self.parts(of: relation)
                guard ["v", "m"].contains(parts.kind) else {
                    throw DatabaseError(kind: .query, message: "\(object.name) is not a view that can be replaced.")
                }
                return ViewDefinition(
                    head: self.viewHead(parts),
                    query: try self.viewQuery(parts, isPretty: true).trimmingCharacters(in: .whitespacesAndNewlines),
                    tail: parts.kind == "m" && !parts.isPopulated ? "WITH NO DATA" : "",
                    recreation: parts.kind == "m" ? try self.recreation(of: parts) : nil)
            }
        }
    }

    func ddlAroundRows(of table: CatalogObject) async throws -> TableScriptAroundRows {
        try await reading {
            try self.withFullNames(find: { try self.relation(table) }) { relation in
                // Parents before their partitions, whatever the oids.
                let tables = try self.rows(
                    """
                    with recursive tree(oid, depth) as (
                      select \(relation)::oid, 0
                      union all
                      select i.inhrelid, t.depth + 1 from tree t join pg_inherits i on i.inhparent = t.oid
                      join pg_class c on c.oid = i.inhrelid where c.relispartition
                    ) select oid from tree order by depth, oid
                    """
                ).compactMap { $0[0] }.map(self.parts)
                if let foreign = tables.first(where: { $0.kind == "f" }) {
                    throw DatabaseError(
                        kind: .query,
                        message: "\(foreign.name) is a foreign table: its rows are on another server, and would be added there again.")
                }
                var before: [String] = []
                var after: [String] = []
                for (index, table) in tables.enumerated() {
                    var statements = self.tableStatements(table, aroundRows: true)
                    // A partition has to be there for the rows; the table
                    // itself goes into a parent of its own at the very end.
                    if index > 0 {
                        statements.table += statements.attaching
                        statements.attaching = []
                    }
                    before += statements.table
                    // Partitions first: what the parent then makes finds theirs, and takes it.
                    after = statements.rest + statements.attaching + after
                }
                return TableScriptAroundRows(before: Self.script(before), after: Self.script(after))
            }
        }
    }

    func counters(of table: CatalogObject) async throws -> String {
        try await reading {
            try self.withFullNames(find: { try self.relation(table) }) { relation in
                var parts = Parts(oid: relation, kind: "r", name: "", persistence: "p", isPopulated: true)
                try self.readSequences(&parts)
                let name = try self.rows("select \(relation)::regclass::text").first?[0] ?? ""
                return Self.script(
                    try parts.sequences.compactMap { sequence in
                        guard let row = try self.rows("select last_value, is_called from \(sequence.name)").first,
                            row[1] == "t", let value = row[0]
                        else { return nil }
                        // The copy's sequence may have another name; an identity column's is the server's to give.
                        let found = "pg_catalog.pg_get_serial_sequence(\(Self.commentLiteral(name)), \(Self.commentLiteral(sequence.plainColumn)))"
                        return "SELECT pg_catalog.setval(\(found), \(value), true)"
                    })
            }
        }
    }

    /// The functions and procedures of each schema, by its name. Aggregates
    /// are left out: the server has no definition to give for one. So are
    /// the server's own, over three thousand of them, and those in a
    /// session's temporary schema. An extension's are marked as such.
    func routines() throws -> [String: [CatalogNode]] {
        // `prokind` came with procedures, in version 11.
        let kind =
            serverVersion >= 110000
            ? "p.prokind::text" : "case when p.proisagg then 'a' when p.proiswindow then 'w' else 'f' end"
        // The schemas `isSystemSchema` says no to.
        let isListed = "n.nspname !~ '^pg_' and n.nspname <> 'information_schema'"
        let (rows, arguments) = try withFullNames(find: {}) {
            let rows = try self.rows(
                """
                select * from (
                  select n.nspname, p.proname, \(kind) as kind,
                         pg_catalog.pg_get_function_identity_arguments(p.oid) as arguments,
                         pg_catalog.pg_get_function_result(p.oid), p.oid::text,
                         exists (select 1 from pg_catalog.pg_depend d
                                 where d.classid = 'pg_catalog.pg_proc'::regclass and d.objid = p.oid
                                   and d.deptype = 'e')
                  from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
                  where \(isListed)
                ) r where kind <> 'a' order by nspname, proname, arguments
                """)
            // `proallargtypes` is null when every argument is only read.
            let arguments = try self.rows(
                """
                select p.oid::text, p.proargnames[a.position], p.proargmodes[a.position]::text,
                       pg_catalog.format_type(a.type, null),
                       pg_catalog.pg_get_function_arg_default(p.oid, a.position::int)
                from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace,
                     lateral unnest(coalesce(p.proallargtypes, p.proargtypes::oid[])) with ordinality a(type, position)
                where \(isListed)
                order by p.oid, a.position
                """)
            return (rows, arguments)
        }
        let byRoutine = Dictionary(grouping: arguments) { $0[0] }
        var routines: [String: [CatalogNode]] = [:]
        for row in rows {
            guard let schema = row[0], let name = row[1] else { continue }
            let isProcedure = row[2] == "p"
            routines[schema, default: []].append(
                CatalogNode(
                    name: name, kind: isProcedure ? "procedure" : "function", detail: row[4], signature: row[3] ?? "",
                    parameters: (byRoutine[row[5]] ?? []).compactMap { Self.parameter($0, ofProcedure: isProcedure) },
                    isFromExtension: row[6] == "t"))
        }
        return routines
    }

    /// Nil for one a call does not pass: a column of the table a function
    /// returns, or a function's `OUT`. A procedure's `OUT` has to be there.
    private static func parameter(_ row: [String?], ofProcedure isProcedure: Bool) -> RoutineParameter? {
        let mode = row[2] ?? "i"
        guard mode != "t", mode != "o" || isProcedure else { return nil }
        return RoutineParameter(
            name: row[1].flatMap { $0.isEmpty ? nil : $0 }, type: row[3] ?? "",
            mode: ["o": "OUT", "b": "INOUT"][mode], defaultValue: row[4].map(withoutCast), isVariadic: mode == "v")
    }

    /// `NULL` for `NULL::integer`: the server writes a cast after each
    /// constant, and the type is next to it already.
    static func withoutCast(_ constant: String) -> String {
        guard let match = constant.wholeMatch(of: /(NULL|'(?:[^']|'')*')::[\w ."\[\](),]+/) else { return constant }
        return String(match.1)
    }

    // MARK: Asking

    /// What the server says when something it is describing was dropped since
    /// the read began: "cache lookup failed for type 1234" (an internal
    /// error) and "invalid internal value for enum: 1234".
    private static let droppedMeanwhile: Set<String?> = ["XX000", "22P03"]

    /// Reads again, at once, when something was dropped during the read: the
    /// drop is done by then, so the next read does not see it. An error that
    /// stays is thrown after the last of `tries`.
    static func readingAgain<T>(tries: Int = 5, if canRead: () -> Bool = { true }, _ read: () throws -> T) throws -> T {
        for _ in 1..<tries {
            do {
                return try read()
            } catch let error as DatabaseError where droppedMeanwhile.contains(error.code) && canRead() {}
        }
        return try read()
    }

    private func reading<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try await onQueue(body)
        } onCancel: {
            self.cancel()
        }
    }

    private func rows(_ sql: String) throws -> [[String?]] {
        try runBlocking(sql, rowLimit: .max).first?.rows ?? []
    }

    /// Reads with nothing on the search path, so the server writes every
    /// name outside `pg_catalog` with its schema, whatever the session's own
    /// path; and on one snapshot. Leaves the session, and a transaction it
    /// is in, as they were, also when it fails or is stopped: so what must
    /// be looked up on the session's own path is `find`'s to do, in here.
    private func withFullNames<Found, T>(find: () throws -> Found, _ body: (Found) throws -> T) throws -> T {
        let isInTransaction = transactionStatus == PQTRANS_INTRANS
        // Not to be stopped themselves: that would fail the transaction, or leave it open.
        _ = try runBlocking(
            isInTransaction ? "savepoint ttyrant_catalog" : "begin isolation level repeatable read read only",
            rowLimit: 0, isCancelable: false)
        defer {
            _ = try? runBlocking(
                isInTransaction
                    ? "rollback to savepoint ttyrant_catalog; release savepoint ttyrant_catalog" : "rollback",
                rowLimit: 0, isCancelable: false)
        }
        let found = try find()
        _ = try rows("set local search_path = ''")
        return try body(found)
    }

    /// The oid of a table or view.
    private func relation(_ object: CatalogObject) throws -> String {
        let schema = object.schema.map(Self.literal) ?? "pg_catalog.current_schema()"
        let kinds =
            switch object.kind {
            case .table: "'r', 'p'"
            case .foreignTable: "'f'"
            case .view: "'v'"
            case .materializedView: "'m'"
            case .function, .procedure: "''"
            }
        let found = try rows(
            """
            select c.oid from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
            where n.nspname = \(schema) and c.relname = \(Self.literal(object.name)) and c.relkind in (\(kinds))
            """)
        guard let oid = found.first?[0] else { throw Self.missing(object) }
        return oid
    }

    private static func missing(_ object: CatalogObject) -> DatabaseError {
        let name = (object.schema.map { $0 + "." } ?? "") + object.name + (object.signature.map { "(\($0))" } ?? "")
        return DatabaseError(kind: .query, message: "There is no \(object.kind.rawValue) \(name).")
    }

    static func literal(_ text: String) -> String {
        // The E form reads the same whatever standard_conforming_strings says.
        "E'" + text.escaping(["\\": "\\\\", "'": "''"]) + "'"
    }

    private static func names(_ json: String?) -> [String] {
        json.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
    }

    // MARK: Reading a table

    /// A table's description, and what only its DDL needs.
    private struct Parts {
        struct Column {
            var name: String  // quoted, as every name here outside `description`
            var isLocal: Bool
            var notNull: String?
            var foreignOptions: String?
        }
        struct Constraint {
            var name: String
            var definition: String
            var isForeignKey: Bool
            var isLocal: Bool
            var isValid: Bool
            var comment: String?
        }
        struct Index {
            var name: String
            var definition: String
            var isForConstraint: Bool
            var comment: String?
        }
        struct Trigger {
            var name: String
            var definition: String
            var enabled: String
            var function: String?
            var comment: String?
        }
        struct Policy {
            var name: String
            /// What follows the table's name in `CREATE POLICY`.
            var rules: String
            var comment: String?
        }
        struct Sequence {
            var name: String
            var column: String
            /// The column's name without quotes.
            var plainColumn: String
            var isIdentity: Bool
            var type: String
            var options: String
        }

        var oid: String
        var kind: String
        var name: String
        var persistence: String
        var storage: String?
        var tablespace: String?
        var accessMethod: String?
        var partitionKey: String?
        /// The parent and the bounds of a partition.
        var partitionOf: (parent: String, bounds: String)?
        var inherits: String?
        var server: String?
        var serverOptions: String?
        var isPopulated: Bool

        var columns: [Column] = []
        var constraints: [Constraint] = []
        var indexes: [Index] = []
        var triggers: [Trigger] = []
        /// `ENABLE` and `FORCE`, as far as each is on.
        var rowSecurity: [String] = []
        var policies: [Policy] = []
        var sequences: [Sequence] = []
        var description = TableDescription(columns: [])
    }

    private func parts(of oid: String) throws -> Parts {
        func options(_ array: String) -> String {
            """
            (select string_agg(quote_ident(option_name) || '=' || quote_literal(option_value), ', ')
             from pg_options_to_table(\(array)))
            """
        }
        let found = try rows(
            """
            select c.relkind::text,
                   case when c.relpersistence = 't' then quote_ident(c.relname)
                        else quote_ident(n.nspname) || '.' || quote_ident(c.relname) end,
                   c.relpersistence::text, \(options("c.reloptions")),
                   (select quote_ident(spcname) from pg_tablespace where oid = c.reltablespace),
                   (select quote_ident(amname) from pg_am
                    where oid = c.relam and amname <> 'heap' and c.relkind in ('r', 'p', 'm')),
                   case when c.relkind = 'p' then pg_get_partkeydef(c.oid) end,
                   case when c.relispartition then pg_get_expr(c.relpartbound, c.oid) end,
                   (select string_agg(inhparent::regclass::text, ', ' order by inhseqno)
                    from pg_inherits where inhrelid = c.oid),
                   s.srvname, (select string_agg(quote_ident(option_name) || ' ' || quote_literal(option_value), ', ')
                               from pg_options_to_table(f.ftoptions)),
                   c.relispopulated, obj_description(c.oid, 'pg_class'),
                   (select spcname from pg_tablespace where oid = coalesce(nullif(c.reltablespace, 0),
                      (select dattablespace from pg_database where datname = current_database())))
            from pg_class c join pg_namespace n on n.oid = c.relnamespace
            left join pg_foreign_table f on f.ftrelid = c.oid
            left join (select oid, quote_ident(srvname) as srvname from pg_foreign_server) s on s.oid = f.ftserver
            where c.oid = \(oid)
            """)
        guard let row = found.first, let kind = row[0], let name = row[1] else {
            throw DatabaseError(kind: .query, message: "The table was dropped while it was read.")
        }
        var parts = Parts(
            oid: oid, kind: kind, name: name, persistence: row[2] ?? "p", storage: row[3], tablespace: row[4],
            accessMethod: row[5], partitionKey: row[6], partitionOf: row[7].flatMap { bounds in row[8].map { ($0, bounds) } },
            inherits: row[7] == nil ? row[8] : nil, server: row[9], serverOptions: row[10], isPopulated: row[11] == "t")
        parts.description.comment = row[12]
        // A view and a foreign table have no storage to put anywhere.
        if ["r", "p", "m"].contains(kind), let tablespace = row[13] {
            parts.description.options = [.init(id: "tablespace", label: "Tablespace", value: tablespace)]
        }
        try readColumns(&parts)
        try readConstraints(&parts)
        try readIndexes(&parts)
        try readTriggers(&parts)
        try readRowSecurity(&parts)
        try readSequences(&parts)
        return parts
    }

    /// `to_jsonb(a) ->>` reads a column of the catalog that older servers lack.
    private func readColumns(_ parts: inout Parts) throws {
        let rows = try rows(
            """
            select a.attname, quote_ident(a.attname), format_type(a.atttypid, a.atttypmod), a.attnotnull,
                   pg_get_expr(d.adbin, d.adrelid), coalesce(to_jsonb(a) ->> 'attidentity', ''),
                   coalesce(to_jsonb(a) ->> 'attgenerated', ''),
                   (select quote_ident(n.nspname) || '.' || quote_ident(l.collname)
                    from pg_collation l join pg_namespace n on n.oid = l.collnamespace
                    where l.oid = a.attcollation and a.attcollation <> t.typcollation),
                   col_description(a.attrelid, a.attnum), a.attislocal,
                   (select string_agg(quote_ident(option_name) || ' ' || quote_literal(option_value), ', ')
                    from pg_options_to_table(a.attfdwoptions)),
                   (select case when k.conname <> c.relname || '_' || a.attname || '_not_null'
                                then 'CONSTRAINT ' || quote_ident(k.conname) || ' ' else '' end
                           || 'NOT NULL' || case when k.connoinherit then ' NO INHERIT' else '' end
                    from pg_constraint k where k.conrelid = c.oid and k.contype = 'n' and k.conkey = array[a.attnum])
            from pg_attribute a join pg_class c on c.oid = a.attrelid join pg_type t on t.oid = a.atttypid
            left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
            where a.attrelid = \(parts.oid) and a.attnum > 0 and not a.attisdropped order by a.attnum
            """)
        for row in rows {
            let expression = row[4]
            let generation: TableDescription.Column.Generation? =
                switch (row[5], row[6]) {
                case ("a", _): .identity(always: true)
                case ("d", _): .identity(always: false)
                case (_, "s"): .expression(expression ?? "", isStored: true)
                case (_, "v"): .expression(expression ?? "", isStored: false)
                default: nil
                }
            let isNullable = row[3] != "t"
            parts.description.columns.append(
                .init(
                    name: row[0] ?? "", type: row[2] ?? "", isNullable: isNullable,
                    defaultValue: generation == nil ? expression : nil, generation: generation, collation: row[7],
                    comment: row[8]))
            parts.columns.append(
                .init(
                    // A partition is written whole and then attached.
                    name: row[1] ?? "", isLocal: row[9] == "t" || parts.partitionOf != nil,
                    // Named since version 18; before, only a flag on the column.
                    notNull: isNullable ? nil : row[11] ?? "NOT NULL", foreignOptions: row[10]))
        }
    }

    private func readConstraints(_ parts: inout Parts) throws {
        func columns(_ relation: String, _ key: String) -> String {
            """
            array_to_json(array(select a.attname::text from unnest(\(key)) with ordinality k(number, place)
              join pg_attribute a on a.attrelid = \(relation) and a.attnum = k.number order by k.place))
            """
        }
        // A key to a partitioned table has a constraint more for each of its
        // partitions, on the same table: the server's business, not the user's.
        let rows = try rows(
            """
            select c.contype::text, c.conname, quote_ident(c.conname), pg_get_constraintdef(c.oid), c.convalidated,
                   c.conislocal, \(columns("c.conrelid", "c.conkey")), pg_get_expr(c.conbin, c.conrelid),
                   coalesce(to_jsonb(c) ->> 'conenforced', 'true'), n.nspname, r.relname,
                   \(columns("c.confrelid", "c.confkey")), c.confdeltype::text, c.confupdtype::text,
                   obj_description(c.oid, 'pg_constraint')
            from pg_constraint c left join pg_class r on r.oid = c.confrelid
            left join pg_namespace n on n.oid = r.relnamespace
            where c.conrelid = \(parts.oid) and c.contype in ('p', 'u', 'x', 'c', 'f')
              and not exists (select 1 from pg_constraint p
                              where p.oid = (to_jsonb(c) ->> 'conparentid')::oid and p.conrelid = c.conrelid)
            order by array_position(array['p', 'u', 'x', 'c', 'f'], c.contype::text), c.conname
            """)
        let actions = ["a": "NO ACTION", "r": "RESTRICT", "c": "CASCADE", "n": "SET NULL", "d": "SET DEFAULT"]
        for row in rows {
            let name = row[1] ?? ""
            let definition = row[3] ?? ""
            let key = TableDescription.Key(name: name, columns: Self.names(row[6]), definition: definition, comment: row[14])
            switch row[0] {
            case "p": parts.description.primaryKey = key
            case "u": parts.description.uniqueConstraints.append(key)
            case "c":
                parts.description.checks.append(
                    .init(name: name, expression: row[7] ?? "", isEnforced: row[8] == "true", definition: definition,
                        comment: row[14]))
            case "f":
                parts.description.foreignKeys.append(
                    .init(
                        name: name, columns: key.columns, referencedSchema: row[9], referencedTable: row[10] ?? "",
                        referencedColumns: Self.names(row[11]), onDelete: actions[row[12] ?? ""] ?? "NO ACTION",
                        onUpdate: actions[row[13] ?? ""] ?? "NO ACTION", definition: definition, comment: row[14]))
            // An exclusion constraint is told by its index.
            default: break
            }
            parts.constraints.append(
                .init(
                    name: row[2] ?? "", definition: definition, isForeignKey: row[0] == "f",
                    isLocal: row[5] == "t" || parts.partitionOf != nil,
                    isValid: row[4] == "t", comment: row[14]))
        }
    }

    /// A key or included column of an index, as `readIndexes` asks for it.
    private struct IndexPart: Decodable {
        var column: String?
        var expression: String
        var descending: Bool
        var included: Bool
    }

    private func readIndexes(_ parts: inout Parts) throws {
        let rows = try rows(
            """
            select c.relname, c.oid::regclass::text, i.indisunique, m.amname,
                   pg_get_expr(i.indpred, i.indrelid), k.conname, pg_get_indexdef(c.oid),
                   obj_description(c.oid, 'pg_class'),
                   (select json_agg(json_build_object(
                             'column', a.attname, 'expression', pg_get_indexdef(c.oid, place, false),
                             'descending', coalesce(i.indoption[place - 1] & 1, 0) = 1,
                             'included', place > coalesce((to_jsonb(i) ->> 'indnkeyatts')::int, i.indnatts)
                           ) order by place)
                    from generate_series(1, i.indnatts::int) place
                    left join pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[place - 1]
                      and a.attnum <> 0)
            from pg_index i join pg_class c on c.oid = i.indexrelid join pg_am m on m.oid = c.relam
            left join pg_constraint k
              on k.conindid = c.oid and k.conrelid = i.indrelid and k.contype in ('p', 'u', 'x')
            where i.indrelid = \(parts.oid) order by c.relname
            """)
        for row in rows {
            let all = try JSONDecoder().decode([IndexPart].self, from: Data((row[8] ?? "[]").utf8))
            let definition = row[6] ?? ""
            parts.description.indexes.append(
                .init(
                    name: row[0] ?? "",
                    parts: all.filter { !$0.included }.map { part in
                        .init(
                            part.column.map { .column($0) } ?? .expression(part.expression),
                            isDescending: part.descending)
                    },
                    includedColumns: all.filter(\.included).compactMap(\.column), isUnique: row[2] == "t",
                    method: row[3] ?? "", predicate: row[4], constraint: row[5], comment: row[7], definition: definition))
            parts.indexes.append(
                .init(name: row[1] ?? "", definition: definition, isForConstraint: row[5] != nil, comment: row[7]))
        }
    }

    /// Not the server's own triggers, and not those a partition has from its
    /// parent, which come back when it is attached.
    private func readTriggers(_ parts: inout Parts) throws {
        let rows = try rows(
            """
            select t.tgname, quote_ident(t.tgname), pg_get_triggerdef(t.oid), t.tgenabled::text,
                   n.nspname, p.proname, pg_get_function_identity_arguments(p.oid),
                   case when l.lanname not in ('internal', 'c') and not exists (
                          select 1 from pg_depend d
                          where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
                        then pg_get_functiondef(p.oid) end,
                   obj_description(t.oid, 'pg_trigger'),
                   (select string_agg(quote_ident(o.tgname) || ' on ' || quote_ident(s.nspname) || '.' || quote_ident(c.relname),
                                      E'\n' order by s.nspname, c.relname, o.tgname)
                    from pg_trigger o join pg_class c on c.oid = o.tgrelid join pg_namespace s on s.oid = c.relnamespace
                    where o.tgfoid = t.tgfoid and o.oid <> t.oid and not o.tgisinternal
                      and coalesce(to_jsonb(o) ->> 'tgparentid', '0') = '0')
            from pg_trigger t join pg_proc p on p.oid = t.tgfoid join pg_namespace n on n.oid = p.pronamespace
            join pg_language l on l.oid = p.prolang
            where t.tgrelid = \(parts.oid) and not t.tgisinternal
              and coalesce(to_jsonb(t) ->> 'tgparentid', '0') = '0'
            order by t.tgname
            """)
        for row in rows {
            let definition = row[2] ?? ""
            parts.description.triggers.append(
                .init(
                    name: row[0] ?? "", definition: definition, isEnabled: row[3] != "D",
                    function: CatalogObject(kind: .function, schema: row[4], name: row[5] ?? "", signature: row[6] ?? ""),
                    functionDefinition: row[7]?.trimmingCharacters(in: .whitespacesAndNewlines),
                    functionUsers: row[9]?.split(separator: "\n").map(String.init) ?? [], comment: row[8]))
            parts.triggers.append(
                .init(
                    name: row[1] ?? "", definition: definition, enabled: row[3] ?? "O", function: row[7], comment: row[8]))
        }
    }

    /// Policies are kept, and written, while row security is off too.
    private func readRowSecurity(_ parts: inout Parts) throws {
        let state = try rows(
            "select relrowsecurity, relforcerowsecurity from pg_class where oid = \(parts.oid)").first ?? []
        parts.rowSecurity = zip(["ENABLE", "FORCE"], state).filter { $0.1 == "t" }.map(\.0)
        // Role 0 is everyone.
        let rows = try rows(
            """
            select quote_ident(p.polname),
                   'AS ' || case when p.polpermissive then 'PERMISSIVE' else 'RESTRICTIVE' end
                     || ' FOR ' || case p.polcmd when 'r' then 'SELECT' when 'a' then 'INSERT' when 'w' then 'UPDATE'
                                                 when 'd' then 'DELETE' else 'ALL' end
                     || ' TO ' || (select string_agg(case when r.role = 0 then 'PUBLIC'
                                                          else quote_ident(pg_get_userbyid(r.role)) end,
                                                     ', ' order by r.place)
                                   from unnest(p.polroles) with ordinality r(role, place))
                     || coalesce(' USING (' || pg_get_expr(p.polqual, p.polrelid) || ')', '')
                     || coalesce(' WITH CHECK (' || pg_get_expr(p.polwithcheck, p.polrelid) || ')', ''),
                   obj_description(p.oid, 'pg_policy')
            from pg_policy p where p.polrelid = \(parts.oid) order by p.polname
            """)
        parts.policies = rows.map { .init(name: $0[0] ?? "", rules: $0[1] ?? "", comment: $0[2]) }
    }

    /// The sequences behind the columns: `serial` ones, which the table owns
    /// but a statement of their own makes, and identity ones.
    private func readSequences(_ parts: inout Parts) throws {
        let rows = try rows(
            """
            select s.seqrelid::regclass::text, quote_ident(a.attname), d.deptype::text, format_type(s.seqtypid, null),
                   s.seqstart, s.seqincrement, s.seqmin, s.seqmax, s.seqcache, s.seqcycle, a.attname
            from pg_depend d join pg_sequence s on s.seqrelid = d.objid
            join pg_attribute a on a.attrelid = d.refobjid and a.attnum = d.refobjsubid
            where d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
              and d.refobjid = \(parts.oid) and d.deptype in ('a', 'i') order by d.refobjsubid, 1
            """)
        for row in rows {
            let type = row[3] ?? "bigint"
            let numbers = row[4...8].map { $0.flatMap(Int64.init) ?? 0 }
            parts.sequences.append(
                .init(
                    name: row[0] ?? "", column: row[1] ?? "", plainColumn: row[10] ?? "", isIdentity: row[2] == "i", type: type,
                    options: Self.sequenceOptions(
                        type: type, start: numbers[0], increment: numbers[1], minimum: numbers[2], maximum: numbers[3],
                        cache: numbers[4], cycles: row[9] == "t")))
        }
    }

    /// Only what differs from what a new sequence gets by itself.
    private static func sequenceOptions(
        type: String, start: Int64, increment: Int64, minimum: Int64, maximum: Int64, cache: Int64, cycles: Bool
    ) -> String {
        let range: (Int64, Int64) =
            switch type {
            case "smallint": (Int64(Int16.min), Int64(Int16.max))
            case "integer": (Int64(Int32.min), Int64(Int32.max))
            default: (Int64.min, Int64.max)
            }
        var options: [String] = []
        if increment != 1 { options.append("INCREMENT BY \(increment)") }
        if minimum != (increment > 0 ? 1 : range.0) { options.append("MINVALUE \(minimum)") }
        if maximum != (increment > 0 ? range.1 : -1) { options.append("MAXVALUE \(maximum)") }
        if start != (increment > 0 ? minimum : maximum) { options.append("START WITH \(start)") }
        if cache != 1 { options.append("CACHE \(cache)") }
        if cycles { options.append("CYCLE") }
        return options.joined(separator: " ")
    }

    // MARK: Writing it

    private func tableDDL(_ table: Parts) throws -> String {
        let statements = tableStatements(table, aroundRows: false)
        return Self.script(statements.table + statements.rest + statements.attaching)
    }

    /// The table itself, what is made on it, and its going into its parent.
    /// With rows to come in between, its foreign keys are of the second: a
    /// row may point to one that comes later.
    private func tableStatements(
        _ table: Parts, aroundRows: Bool
    ) -> (table: [String], rest: [String], attaching: [String]) {
        var statements: [String] = []
        let owned = table.sequences.filter { !$0.isIdentity }
        for sequence in owned {
            statements.append(
                "CREATE \(table.persistence == "t" ? "TEMPORARY " : "")SEQUENCE \(sequence.name)" + (sequence.type == "bigint" ? "" : " AS \(sequence.type)")
                    + (sequence.options.isEmpty ? "" : " " + sequence.options))
        }

        let columns = Array(zip(table.columns, table.description.columns))
        var lines = columns.filter(\.0.isLocal).map { column, described in
            columnDDL(column, described, table.sequences.first { $0.isIdentity && $0.column == column.name })
        }
        // One that was never checked against the rows is added after, where it can say so.
        let constraints = table.constraints.filter(\.isLocal)
        let isLater: (Parts.Constraint) -> Bool = { !$0.isValid || (aroundRows && $0.isForeignKey) }
        lines += constraints.filter { !isLater($0) }.map { "CONSTRAINT \($0.name) \($0.definition)" }

        let kind =
            switch (table.kind, table.persistence) {
            case ("f", _): "FOREIGN TABLE"
            case (_, "u"): "UNLOGGED TABLE"
            case (_, "t"): "TEMPORARY TABLE"
            default: "TABLE"
            }
        var create = "CREATE \(kind) \(table.name) (" + (lines.isEmpty ? ")" : "\n    " + lines.joined(separator: ",\n    ") + "\n)")
        if let parents = table.inherits { create += "\nINHERITS (\(parents))" }
        if let key = table.partitionKey { create += "\nPARTITION BY \(key)" }
        if let server = table.server { create += "\nSERVER \(server)" }
        if let options = table.serverOptions { create += "\nOPTIONS (\(options))" }
        create += storageDDL(table)
        statements.append(create)

        let alter = "ALTER \(table.kind == "f" ? "FOREIGN TABLE" : "TABLE") ONLY \(table.name)"
        // An inherited column is the parent's to define; what the table says of its own is not.
        for (column, described) in columns where !column.isLocal {
            if let value = described.defaultValue {
                statements.append("\(alter) ALTER COLUMN \(column.name) SET DEFAULT \(value)")
            }
            if !described.isNullable { statements.append("\(alter) ALTER COLUMN \(column.name) SET NOT NULL") }
        }
        let made = statements
        statements = owned.map { "ALTER SEQUENCE \($0.name) OWNED BY \(table.name).\($0.column)" }
        statements += constraints.filter(isLater).map { constraint in
            // A partitioned table's key is its partitions' too, and refuses ONLY.
            let alter = constraint.isForeignKey && table.kind == "p" ? "ALTER TABLE \(table.name)" : alter
            return "\(alter) ADD CONSTRAINT \(constraint.name) \(constraint.definition)"
        }
        statements += table.indexes.filter { !$0.isForConstraint }.map(\.definition)
        statements += triggerDDL(table)
        statements += table.policies.map { "CREATE POLICY \($0.name) ON \(table.name) \($0.rules)" }
        statements += table.rowSecurity.map { "\(alter) \($0) ROW LEVEL SECURITY" }
        statements += commentDDL(table)
        let attaching = table.partitionOf.map { "ALTER TABLE ONLY \($0.parent) ATTACH PARTITION \(table.name) \($0.bounds)" }
        return (made, statements, attaching.map { [$0] } ?? [])
    }

    private func columnDDL(
        _ column: Parts.Column, _ described: TableDescription.Column, _ identity: Parts.Sequence?
    ) -> String {
        var line = "\(column.name) \(described.type)"
        if let options = column.foreignOptions { line += " OPTIONS (\(options))" }
        if let collation = described.collation { line += " COLLATE \(collation)" }
        switch described.generation {
        case .expression(let expression, let isStored)?:
            line += " GENERATED ALWAYS AS (\(expression)) \(isStored ? "STORED" : "VIRTUAL")"
        case .identity(let always)?:
            // Without a sequence it is a partition's, and its parent's to give when it is attached.
            if let identity {
                line += " GENERATED \(always ? "ALWAYS" : "BY DEFAULT") AS IDENTITY"
                if !identity.options.isEmpty { line += " (\(identity.options))" }
            }
        case .autoIncrement?, nil:
            if let value = described.defaultValue { line += " DEFAULT \(value)" }
        }
        if let notNull = column.notNull { line += " \(notNull)" }
        return line
    }

    private func storageDDL(_ parts: Parts) -> String {
        var clauses = ""
        if let method = parts.accessMethod { clauses += "\nUSING \(method)" }
        if let options = parts.storage { clauses += "\nWITH (\(options))" }
        if let tablespace = parts.tablespace { clauses += "\nTABLESPACE \(tablespace)" }
        return clauses
    }

    /// The functions first, each once, then the triggers.
    private func triggerDDL(_ parts: Parts) -> [String] {
        var functions: [String] = []
        for case let function? in parts.triggers.map(\.function) where !functions.contains(function) {
            functions.append(function)
        }
        let states = ["D": "DISABLE", "R": "ENABLE REPLICA", "A": "ENABLE ALWAYS"]
        return functions + parts.triggers.map(\.definition)
            + parts.triggers.compactMap { trigger in
                states[trigger.enabled].map { "ALTER TABLE \(parts.name) \($0) TRIGGER \(trigger.name)" }
            }
    }

    private func commentDDL(_ parts: Parts) -> [String] {
        let kind = ["v": "VIEW", "m": "MATERIALIZED VIEW", "f": "FOREIGN TABLE"][parts.kind] ?? "TABLE"
        var comments: [String] = []
        func add(_ what: String, _ comment: String?) {
            if let comment { comments.append("COMMENT ON \(what) IS \(Self.commentLiteral(comment))") }
        }
        add("\(kind) \(parts.name)", parts.description.comment)
        for (column, described) in zip(parts.columns, parts.description.columns) {
            add("COLUMN \(parts.name).\(column.name)", described.comment)
        }
        for constraint in parts.constraints { add("CONSTRAINT \(constraint.name) ON \(parts.name)", constraint.comment) }
        for index in parts.indexes { add("INDEX \(index.name)", index.comment) }
        for policy in parts.policies { add("POLICY \(policy.name) ON \(parts.name)", policy.comment) }
        for trigger in parts.triggers { add("TRIGGER \(trigger.name) ON \(parts.name)", trigger.comment) }
        return comments
    }

    private func viewDDL(_ view: Parts) throws -> String {
        Self.script(
            [try createView(view)] + view.indexes.filter { !$0.isForConstraint }.map(\.definition) + triggerDDL(view)
                + commentDDL(view))
    }

    private func createView(_ view: Parts) throws -> String {
        var create = "\(viewHead(view))\n\(try viewQuery(view))"
        if view.kind == "m", !view.isPopulated { create += "\nWITH NO DATA" }
        return create
    }

    /// `isPretty` leaves out the parentheses it can do without.
    private func viewQuery(_ view: Parts, isPretty: Bool = false) throws -> String {
        let query = try rows("select pg_get_viewdef(\(view.oid)::oid, \(isPretty))").first?[0] ?? ""
        return query.hasSuffix(";") ? String(query.dropLast()) : query
    }

    private func viewHead(_ view: Parts) -> String {
        let kind =
            view.kind == "m"
            ? "CREATE MATERIALIZED VIEW" : "CREATE OR REPLACE \(view.persistence == "t" ? "TEMPORARY " : "")VIEW"
        return "\(kind) \(view.name)\(storageDDL(view)) AS"
    }

    /// Dropped without CASCADE, so the server refuses while others need it.
    private func recreation(of view: Parts) throws -> ViewDefinition.Recreation {
        let restore =
            view.indexes.map(\.definition) + (try storageSettings(of: view)) + commentDDL(view) + (try ownership(of: view))
        return .init(drop: "DROP MATERIALIZED VIEW \(view.name)", restore: restore)
    }

    /// What was set on a materialized view, its columns and its indexes after
    /// they were made, and its extended statistics. `pg_attver` is not a
    /// setting: servers from 18.7 on keep a column's version there themselves.
    private func storageSettings(of view: Parts) throws -> [String] {
        let name = Self.literal(view.name)
        let column = "'ALTER MATERIALIZED VIEW ' || \(name) || ' ALTER COLUMN ' || quote_ident(a.attname) || ' SET '"
        return try rows(
            """
            select 'ALTER INDEX ' || c.oid::regclass || ' SET TABLESPACE ' || quote_ident(t.spcname), 1 as place, c.relname as name
            from pg_index i join pg_class c on c.oid = i.indexrelid join pg_tablespace t on t.oid = c.reltablespace
            where i.indrelid = \(view.oid)
            union all
            select 'ALTER MATERIALIZED VIEW ' || \(name) || ' CLUSTER ON ' || quote_ident(c.relname), 2, c.relname
            from pg_index i join pg_class c on c.oid = i.indexrelid where i.indrelid = \(view.oid) and i.indisclustered
            union all
            select 'ALTER INDEX ' || c.oid::regclass || ' ALTER COLUMN ' || a.attnum || ' SET STATISTICS ' || a.attstattarget,
                   3, c.relname
            from pg_index i join pg_class c on c.oid = i.indexrelid join pg_attribute a on a.attrelid = c.oid
            where i.indrelid = \(view.oid) and a.attstattarget >= 0
            union all
            select s.setting, 4, a.attname
            from pg_attribute a join pg_type t on t.oid = a.atttypid
            cross join lateral (values
              (case when a.attstattarget >= 0 then \(column) || 'STATISTICS ' || a.attstattarget end),
              (case when a.attstorage <> t.typstorage
                    then \(column) || 'STORAGE ' || case a.attstorage when 'p' then 'PLAIN' when 'e' then 'EXTERNAL'
                                                      when 'm' then 'MAIN' else 'EXTENDED' end end),
              (case to_jsonb(a) ->> 'attcompression' when 'p' then \(column) || 'COMPRESSION pglz'
                                                     when 'l' then \(column) || 'COMPRESSION lz4' end),
              (\(column) || '(' || (select string_agg(quote_ident(option_name) || '=' || quote_literal(option_value), ', ')
                                    from pg_options_to_table(a.attoptions)
                                    where option_name <> 'pg_attver') || ')')) s(setting)
            where a.attrelid = \(view.oid) and a.attnum > 0 and not a.attisdropped and s.setting is not null
            union all
            select pg_get_statisticsobjdef(s.oid), 5, s.stxname from pg_statistic_ext s where s.stxrelid = \(view.oid)
            order by place, name
            """).compactMap { $0[0] }
    }

    /// The owner, then exactly the privileges it had: a new one starts with
    /// those its maker has set as defaults.
    private func ownership(of view: Parts) throws -> [String] {
        let name = Self.literal(view.name)
        let who = "case when a.grantee = 0 then 'PUBLIC' else quote_ident(pg_get_userbyid(a.grantee)) end"
        let found = try rows(
            """
            select quote_ident(pg_get_userbyid(relowner)), relacl is not null from pg_class where oid = \(view.oid)
            """)
        guard let owner = found.first?[0] else { return [] }
        let revoke = """
            declare who text;
            begin
              for who in select distinct \(who) from pg_catalog.pg_class c, pg_catalog.aclexplode(c.relacl) a
                         where c.oid = \(name)::pg_catalog.regclass and a.grantee <> c.relowner
              loop execute 'REVOKE ALL ON ' || \(name) || ' FROM ' || who; end loop;
            end
            """
        var statements = ["ALTER MATERIALIZED VIEW \(view.name) OWNER TO \(owner)", "DO \(Self.literal(revoke))"]
        // Never granted or revoked, the owner has all of them.
        if found.first?[1] == "t" { statements.append("REVOKE ALL ON \(view.name) FROM \(owner)") }
        let grants = try rows(
            """
            select 'GRANT ' || string_agg(privilege, ', ' order by privilege) || ' ON ' || \(name) || ' TO ' || who
                   || case when is_grantable then ' WITH GRANT OPTION' else '' end
            from (select distinct a.privilege_type as privilege, \(who) as who, a.is_grantable
                  from pg_class c, aclexplode(c.relacl) a where c.oid = \(view.oid)
                  union
                  select a.privilege_type || ' (' || quote_ident(t.attname) || ')', \(who), a.is_grantable
                  from pg_attribute t, aclexplode(t.attacl) a
                  where t.attrelid = \(view.oid) and t.attnum > 0 and not t.attisdropped) g
            group by who, is_grantable order by who, is_grantable
            """)
        return statements + grants.compactMap { $0[0] }
    }

    private func routineDDL(_ routine: CatalogObject) throws -> String {
        let kind = serverVersion >= 110000 ? "p.prokind::text" : "case when p.proisagg then 'a' else 'f' end"
        let found = try rows(
            """
            select pg_get_functiondef(p.oid), obj_description(p.oid, 'pg_proc'),
                   quote_ident(n.nspname) || '.' || quote_ident(p.proname)
                     || '(' || pg_get_function_identity_arguments(p.oid) || ')'
            from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = \(Self.literal(routine.schema ?? "")) and p.proname = \(Self.literal(routine.name))
              and \(kind) in (\(routine.kind == .procedure ? "'p'" : "'f', 'w'"))
              \(routine.signature.map { "and pg_get_function_identity_arguments(p.oid) = \(Self.literal($0))" } ?? "")
            """)
        guard let row = found.first, let definition = row[0] else { throw Self.missing(routine) }
        guard found.count == 1 else {
            throw DatabaseError(
                kind: .query, message: "There are \(found.count) of \(routine.name): its arguments must say which.")
        }
        let comment = row[1].map {
            "COMMENT ON \(routine.kind == .procedure ? "PROCEDURE" : "FUNCTION") \(row[2] ?? "") IS \(Self.commentLiteral($0))"
        }
        return Self.script([definition] + [comment].compactMap { $0 })
    }

    static func commentLiteral(_ text: String) -> String {
        text.utf8.contains(UInt8(ascii: "\\")) ? literal(text) : "'" + text.escaping(["'": "''"]) + "'"
    }

    private static func script(_ statements: [String]) -> String {
        statements.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) + ";\n" }.joined(separator: "\n")
    }
}

// MARK: - Duplicating a table

extension PostgresConnection {
    /// All in one transaction. `LIKE` copies most of a table; what it leaves
    /// out is written here, but for owners, privileges, rules and replica
    /// identity. A partitioned table, a partition and one that inherits
    /// become a plain table, with the rows a query of the original gives.
    func script(duplicating table: CatalogObject, as copy: TableDuplicate) async throws -> TableDuplicateScript {
        guard copy.name.utf8.count <= 63 else {
            // The server cuts a longer one short, and only gives a notice of it.
            throw DatabaseError(kind: .query, message: "A PostgreSQL name can be at most 63 bytes long.")
        }
        return try await reading {
            try self.withFullNames(find: { try self.relation(table) }) { relation in
                let statements = try self.duplicate(self.parts(of: relation), as: copy)
                return TableDuplicateScript(create: Self.script(["BEGIN"] + statements + ["COMMIT"]))
            }
        }
    }

    private static func quoted(_ name: String) -> String { "\"" + name.escaping(["\"": "\"\""]) + "\"" }

    private func duplicate(_ table: Parts, as copy: TableDuplicate) throws -> [String] {
        // Everything that shares its names with tables: indexes and sequences too.
        let names = try rows(
            """
            select n.nspname, c.relname, case when c.oid = \(table.oid) then quote_ident(c.relname) end
            from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.oid = (select relnamespace from pg_class where oid = \(table.oid))
            """)
        let schema = names.first?[0] ?? ""
        let oldName = names.lazy.compactMap { $0[2] }.first ?? ""
        var taken = Set(names.compactMap { $0[1] })
        func full(_ name: String) -> String { "\(Self.quoted(schema)).\(Self.quoted(name))" }
        let name = full(copy.name)
        let columns = Array(zip(table.columns, table.description.columns))
        let persistence = table.persistence == "u" ? "UNLOGGED " : ""

        // The rows as they are, or an error: without this, row security would
        // leave out those this user may not see, and not say so.
        var statements = copy.includesRows ? ["SET LOCAL row_security = off"] : []
        // A serial column of the copy would draw from the original's sequence.
        var sequences: [(from: Parts.Sequence, name: String)] = []
        for sequence in table.sequences where !sequence.isIdentity {
            let own = TableDuplicate.freeName(
                for: "\(copy.name)_\(sequence.plainColumn)", suffix: "_seq", isTaken: taken.contains)
            taken.insert(own)
            sequences.append((sequence, full(own)))
            statements.append(
                "CREATE SEQUENCE \(full(own)) AS \(sequence.type)" + (sequence.options.isEmpty ? "" : " " + sequence.options))
        }
        statements.append("CREATE \(persistence)TABLE \(name) (LIKE \(table.name) INCLUDING ALL)" + storageDDL(table))
        for (column, described) in columns {
            guard let value = described.defaultValue else { continue }
            let own = sequences.reduce(value) { value, sequence in
                value.replacingOccurrences(
                    of: Self.commentLiteral(sequence.from.name) + "::regclass",
                    with: Self.commentLiteral(sequence.name) + "::regclass")
            }
            if own != value { statements.append("ALTER TABLE \(name) ALTER COLUMN \(column.name) SET DEFAULT \(own)") }
        }
        statements += sequences.map { "ALTER SEQUENCE \($0.name) OWNED BY \(name).\($0.from.column)" }
        // `LIKE` makes a check the rows were never held to into one they are.
        let unchecked = table.constraints.filter { !$0.isValid && $0.definition.hasPrefix("CHECK") }
        statements += unchecked.map { "ALTER TABLE \(name) DROP CONSTRAINT \($0.name)" }

        if copy.includesRows {
            // A computed column computes its own.
            let filled = columns.filter { if case .expression? = $0.1.generation { false } else { true } }.map(\.0.name)
                .joined(separator: ", ")
            let identities = columns.filter { if case .identity? = $0.1.generation { true } else { false } }
            statements.append(
                "INSERT INTO \(name)" + (filled.isEmpty ? "" : " (\(filled))")
                    + (identities.isEmpty ? "" : " OVERRIDING SYSTEM VALUE") + " SELECT \(filled) FROM \(table.name)")
            // After the rows, so that none of them is past its counter.
            func own(_ column: String) -> String {
                "pg_catalog.pg_get_serial_sequence(\(Self.commentLiteral(name)), \(Self.commentLiteral(column)))"
            }
            for sequence in table.sequences {
                let to = sequences.first { $0.from.name == sequence.name }.map { Self.commentLiteral($0.name) } ?? own(sequence.plainColumn)
                statements.append("SELECT pg_catalog.setval(\(to), last_value, is_called) FROM \(sequence.name)")
            }
            // A partition's identity column draws from its parent's sequence.
            for (column, described) in identities where !table.sequences.contains(where: { $0.isIdentity && $0.column == column.name }) {
                statements.append(
                    "SELECT pg_catalog.setval(\(own(described.name)), coalesce(max(\(column.name)), 1), max(\(column.name)) IS NOT NULL) FROM \(name)")
            }
        }

        // From here on after the rows, which these could change or refuse.
        var constraints = unchecked
        if copy.parts.contains(.foreignKeys) { constraints += table.constraints.filter(\.isForeignKey) }
        for constraint in constraints {
            var definition = constraint.definition
            // A key into the table itself is one into the copy itself.
            if constraint.isForeignKey, let itself = definition.range(of: " REFERENCES \(table.name)(") {
                definition.replaceSubrange(itself, with: " REFERENCES \(name)(")
            }
            statements.append("ALTER TABLE \(name) ADD CONSTRAINT \(constraint.name) \(definition)")
            if let comment = constraint.comment {
                statements.append("COMMENT ON CONSTRAINT \(constraint.name) ON \(name) IS \(Self.commentLiteral(comment))")
            }
        }
        if copy.parts.contains(.triggers) {
            var own = table
            own.name = name
            for (place, trigger) in table.triggers.enumerated() {
                // Its function is there already, and is the original's too.
                own.triggers[place].function = nil
                if let on = trigger.definition.range(of: " ON \(table.name) ") {
                    own.triggers[place].definition.replaceSubrange(on, with: " ON \(name) ")
                }
            }
            statements += triggerDDL(own)
            for case let (name, comment?) in own.triggers.map({ ($0.name, $0.comment) }) {
                statements.append("COMMENT ON TRIGGER \(name) ON \(own.name) IS \(Self.commentLiteral(comment))")
            }
        }
        if copy.parts.contains(.rowSecurity) {
            for policy in table.policies {
                let rules = Self.rules(policy.rules, columns: table.columns.map(\.name), of: oldName, for: Self.quoted(copy.name))
                statements.append("CREATE POLICY \(policy.name) ON \(name) \(rules)")
                if let comment = policy.comment {
                    statements.append("COMMENT ON POLICY \(policy.name) ON \(name) IS \(Self.commentLiteral(comment))")
                }
            }
            statements += table.rowSecurity.map { "ALTER TABLE \(name) \($0) ROW LEVEL SECURITY" }
        }
        if let comment = table.description.comment {
            statements.append("COMMENT ON TABLE \(name) IS \(Self.commentLiteral(comment))")
        }
        return statements
    }

    /// A policy's rules for a copy. Beside a subquery the server writes the
    /// table's columns with its name (`orders.owner`), which there is another.
    /// Strings and quoted names are stepped over whole.
    private static func rules(_ rules: String, columns: [String], of table: String, for copy: String) -> String {
        let columns = (columns + ["*"]).map(NSRegularExpression.escapedPattern).joined(separator: "|")
        let table = NSRegularExpression.escapedPattern(for: table)
        let pattern = #"(?<![\w$".])("# + table + #")(?=\.(?:"# + columns + #")(?![\w$]))|'(?:[^']|'')*'|"(?:[^"]|"")*""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return rules }
        let own = NSMutableString(string: rules)
        for match in regex.matches(in: rules, range: NSRange(location: 0, length: own.length)).reversed()
        where match.range(at: 1).location != NSNotFound {
            own.replaceCharacters(in: match.range(at: 1), with: copy)
        }
        return own as String
    }
}
