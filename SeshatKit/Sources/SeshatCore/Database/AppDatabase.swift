import Foundation
import GRDB

/// The app's single SQLite database.
///
/// Times are stored as whole seconds since 1970 in UTC. A record's own UTC
/// offset is kept beside it (`tz_offset`, minutes) so local days can be
/// worked out later.
public final class AppDatabase: Sendable {
    public let pool: DatabasePool
    public let url: URL

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: """
                PRAGMA cache_size = -131072;
                PRAGMA temp_store = MEMORY;
                PRAGMA mmap_size = 1073741824;
                PRAGMA journal_size_limit = 67108864;
                """)
        }
        self.url = url
        self.pool = try DatabasePool(path: url.path, configuration: config)
        try Self.migrator.migrate(pool)
    }

    /// ~/Library/Application Support/Seshat/seshat.sqlite
    public static func defaultURL() throws -> URL {
        // For trying things on a copy: SESHAT_DATABASE names another database file.
        if let other = ProcessInfo.processInfo.environment["SESHAT_DATABASE"] { return URL(fileURLWithPath: other) }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appendingPathComponent("Seshat", isDirectory: true).appendingPathComponent("seshat.sqlite")
    }

    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.execute(sql: """
            CREATE TABLE imports (
                id INTEGER PRIMARY KEY,
                kind TEXT NOT NULL,                 -- 'export' or 'feed'
                file_path TEXT NOT NULL,
                file_size INTEGER NOT NULL,
                export_date INTEGER,
                started_at REAL NOT NULL,
                finished_at REAL,
                status TEXT NOT NULL,               -- running, finished, cancelled, failed
                checkpoint INTEGER NOT NULL DEFAULT 0, -- records committed, in file order
                records_read INTEGER NOT NULL DEFAULT 0,
                records_added INTEGER NOT NULL DEFAULT 0,
                records_held INTEGER NOT NULL DEFAULT 0,
                workouts_added INTEGER NOT NULL DEFAULT 0,
                routes_added INTEGER NOT NULL DEFAULT 0,
                ecgs_added INTEGER NOT NULL DEFAULT 0,
                skipped TEXT,                       -- JSON list of {what, count, why}
                error TEXT,
                seconds REAL
            );

            CREATE TABLE sources (
                id INTEGER PRIMARY KEY,
                name TEXT NOT NULL UNIQUE,
                kind TEXT                           -- watch, phone, app
            );

            CREATE TABLE devices (
                id INTEGER PRIMARY KEY,
                description TEXT NOT NULL UNIQUE,   -- HKDevice text with its memory address removed
                name TEXT, manufacturer TEXT, model TEXT, hardware TEXT, software TEXT
            );

            CREATE TABLE source_versions (
                id INTEGER PRIMARY KEY,
                version TEXT NOT NULL UNIQUE
            );

            CREATE TABLE units (
                id INTEGER PRIMARY KEY,
                unit TEXT NOT NULL UNIQUE
            );

            CREATE TABLE measures (
                id INTEGER PRIMARY KEY,
                identifier TEXT NOT NULL UNIQUE,    -- HealthKit type identifier
                name TEXT NOT NULL,
                unit TEXT,
                group_name TEXT NOT NULL,
                kind TEXT NOT NULL                  -- total, reading, category, correlation
            );

            -- value holds a REAL for quantities and TEXT for categories ('' when absent).
            -- It has no declared type so SQLite keeps each value as given.
            CREATE TABLE records (
                id INTEGER PRIMARY KEY,
                measure_id INTEGER NOT NULL,
                source_id INTEGER NOT NULL,
                start INTEGER NOT NULL,
                end INTEGER NOT NULL,
                value NOT NULL,
                unit_id INTEGER,
                version_id INTEGER,
                device_id INTEGER,
                created INTEGER,
                tz_offset INTEGER,
                metadata TEXT,
                import_id INTEGER NOT NULL
            );
            -- The duplicate rule: measure, source, start, end and value. Its column order also
            -- serves time-range reads of one measure.
            CREATE UNIQUE INDEX records_identity ON records(measure_id, start, source_id, end, value);

            CREATE TABLE correlations (
                id INTEGER PRIMARY KEY,
                measure_id INTEGER NOT NULL,
                source_id INTEGER NOT NULL,
                start INTEGER NOT NULL,
                end INTEGER NOT NULL,
                version_id INTEGER, device_id INTEGER, created INTEGER, tz_offset INTEGER,
                detail TEXT NOT NULL,               -- the whole element as JSON
                import_id INTEGER NOT NULL,
                UNIQUE (measure_id, source_id, start, end)
            );

            CREATE TABLE workouts (
                id INTEGER PRIMARY KEY,
                activity_type TEXT NOT NULL,
                source_id INTEGER NOT NULL,
                start INTEGER NOT NULL,
                end INTEGER NOT NULL,
                version_id INTEGER, device_id INTEGER, created INTEGER, tz_offset INTEGER,
                duration REAL,                      -- seconds
                energy_kcal REAL,
                distance_km REAL,
                route_file TEXT,
                detail TEXT NOT NULL,               -- the whole element as JSON
                import_id INTEGER NOT NULL,
                UNIQUE (activity_type, source_id, start, end)
            );

            CREATE TABLE routes (
                id INTEGER PRIMARY KEY,
                file TEXT NOT NULL UNIQUE,          -- e.g. route_2023-05-12_6.49am.gpx
                start INTEGER, end INTEGER,
                point_count INTEGER NOT NULL,
                import_id INTEGER NOT NULL
            );
            CREATE TABLE route_points (
                route_id INTEGER NOT NULL,
                time REAL NOT NULL,
                lat REAL NOT NULL, lon REAL NOT NULL,
                ele REAL, speed REAL, course REAL, h_acc REAL, v_acc REAL
            );
            CREATE INDEX route_points_route ON route_points(route_id, time);

            CREATE TABLE ecgs (
                id INTEGER PRIMARY KEY,
                recorded_at INTEGER NOT NULL UNIQUE,
                classification TEXT,
                symptoms TEXT,
                software_version TEXT,
                device TEXT,
                sample_rate REAL,
                lead TEXT,
                unit TEXT,
                sample_count INTEGER NOT NULL,
                samples BLOB NOT NULL,              -- little-endian Float32
                file TEXT,
                import_id INTEGER NOT NULL
            );

            CREATE TABLE activity_summaries (
                date TEXT PRIMARY KEY,              -- yyyy-MM-dd
                detail TEXT NOT NULL,
                import_id INTEGER NOT NULL
            );

            -- Filled after each import: one row per measure and source.
            CREATE TABLE measure_sources (
                measure_id INTEGER NOT NULL,
                source_id INTEGER NOT NULL,
                record_count INTEGER NOT NULL,
                first INTEGER, last INTEGER,
                PRIMARY KEY (measure_id, source_id)
            ) WITHOUT ROWID;

            -- Steps 2 to 5 fill these.
            CREATE TABLE priorities (
                measure_id INTEGER NOT NULL,
                source_id INTEGER NOT NULL,
                position INTEGER NOT NULL,
                used INTEGER NOT NULL DEFAULT 1,
                PRIMARY KEY (measure_id, source_id)
            ) WITHOUT ROWID;
            CREATE TABLE merged (
                measure_id INTEGER NOT NULL,
                start INTEGER NOT NULL,
                end INTEGER NOT NULL,
                value REAL NOT NULL,
                source_id INTEGER
            );
            CREATE INDEX merged_measure ON merged(measure_id, start);
            CREATE TABLE summaries (
                measure_id INTEGER NOT NULL,
                size TEXT NOT NULL,                 -- hour, day, week, month
                bucket INTEGER NOT NULL,
                min REAL, max REAL, avg REAL, sum REAL, count INTEGER,
                PRIMARY KEY (measure_id, size, bucket)
            ) WITHOUT ROWID;
            CREATE TABLE boards (
                id INTEGER PRIMARY KEY,
                name TEXT NOT NULL,
                position INTEGER NOT NULL
            );
            CREATE TABLE tiles (
                id INTEGER PRIMARY KEY,
                board_id INTEGER NOT NULL REFERENCES boards(id) ON DELETE CASCADE,
                measure_id INTEGER NOT NULL,
                position INTEGER NOT NULL,
                width INTEGER NOT NULL DEFAULT 1,
                height INTEGER NOT NULL DEFAULT 1,
                pinned_range TEXT
            );
            CREATE TABLE checks (
                id INTEGER PRIMARY KEY,
                measure_id INTEGER NOT NULL,
                day TEXT NOT NULL,
                apple_value REAL NOT NULL,
                UNIQUE (measure_id, day)
            );
            """)
        }
        m.registerMigration("v2-merge") { db in
            // Which record each merged piece came from, so a day can be traced back to its records.
            try db.execute(sql: "ALTER TABLE merged ADD COLUMN record_id INTEGER")
            try db.execute(sql: "CREATE INDEX merged_record ON merged(record_id)")
        }
        m.registerMigration("v3-summaries") { db in
            // Chart points per measure, series and size. source_id 0 is the measure's main series
            // (the merge, or the highest source in each hour); other rows are one source alone.
            try db.execute(sql: """
                DROP TABLE summaries;
                CREATE TABLE summaries (
                    measure_id INTEGER NOT NULL,
                    source_id INTEGER NOT NULL,
                    size TEXT NOT NULL,                 -- hour, day, week, month
                    bucket INTEGER NOT NULL,            -- start of the local hour, day, week or month (epoch seconds)
                    min REAL NOT NULL, max REAL NOT NULL, sum REAL NOT NULL,
                    count INTEGER NOT NULL,             -- records (readings) or record pieces (totals)
                    days INTEGER NOT NULL,              -- days with data in the bucket
                    top_source INTEGER NOT NULL,        -- the source that gave most of the bucket
                    PRIMARY KEY (measure_id, source_id, size, bucket)
                ) WITHOUT ROWID;
                """)
        }
        m.registerMigration("v4-boards") { db in
            // Each board keeps its own range and source choice (nil: the merged line).
            try db.execute(sql: """
                ALTER TABLE boards ADD COLUMN range TEXT NOT NULL DEFAULT '30D';
                ALTER TABLE boards ADD COLUMN source_id INTEGER;
                CREATE INDEX tiles_board ON tiles (board_id, position);
                """)
        }
        m.registerMigration("v5-feed") { db in
            // A feed file is often rewritten under the same name, so its date is part of what was imported.
            try db.execute(sql: "ALTER TABLE imports ADD COLUMN file_modified REAL")
        }
        m.registerMigration("v6-devices") { db in
            // Second brief, step 1. What was a source (one sourceName) is now a device; what was a
            // device (one HKDevice description) is now hardware. Records, workouts and correlations
            // point at a device. Ids are kept, so nothing held is renumbered.
            try db.execute(sql: """
                ALTER TABLE devices RENAME TO hardware;
                ALTER TABLE sources RENAME TO devices;
                ALTER TABLE records RENAME COLUMN device_id TO hardware_id;
                ALTER TABLE records RENAME COLUMN source_id TO device_id;
                ALTER TABLE workouts RENAME COLUMN device_id TO hardware_id;
                ALTER TABLE workouts RENAME COLUMN source_id TO device_id;
                ALTER TABLE correlations RENAME COLUMN device_id TO hardware_id;
                ALTER TABLE correlations RENAME COLUMN source_id TO device_id;
                ALTER TABLE measure_sources RENAME TO measure_devices;
                ALTER TABLE measure_devices RENAME COLUMN source_id TO device_id;

                -- One row per name as it appears in the export: its source, kind (watch, phone, app,
                -- unsorted), place inside the source, used, and how many records it has written when.
                ALTER TABLE devices ADD COLUMN source_id INTEGER;
                ALTER TABLE devices ADD COLUMN position INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE devices ADD COLUMN used INTEGER NOT NULL DEFAULT 1;
                ALTER TABLE devices ADD COLUMN record_count INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE devices ADD COLUMN first INTEGER;
                ALTER TABLE devices ADD COLUMN last INTEGER;
                ALTER TABLE devices ADD COLUMN kind_reason TEXT;
                CREATE INDEX devices_source ON devices (source_id, position);

                -- What gets a place in the priority order: one app, or a set of devices of one type.
                -- Until devices are combined, each device is its own source with the same id, so
                -- priorities, merged, summaries and boards (keyed by source_id) mean what they did.
                CREATE TABLE sources (
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL,
                    kind TEXT NOT NULL,             -- watch, phone, app, unsorted
                    position INTEGER NOT NULL,
                    used INTEGER NOT NULL DEFAULT 1,
                    is_app INTEGER NOT NULL         -- 1: one app; 0: a set of devices
                );
                """)
            try Devices.refreshForV6(db)
        }
        m.registerMigration("v7-combined-sources") { db in
            // Second brief, step 2. Devices of one type become one source, and one order held on
            // sources and devices replaces the prototype's order per measure.
            try db.execute(sql: """
                ALTER TABLE devices ADD COLUMN is_new INTEGER NOT NULL DEFAULT 0;   -- joined a source in a later import; not yet seen
                ALTER TABLE merged ADD COLUMN device_id INTEGER;                     -- merged.source_id is now the combined source
                """)
            try SourceOrder.moveFromPrototype(db)
            try db.execute(sql: "DROP TABLE priorities")
            // Everything keyed by source (merges, per-source chart lines) is rebuilt for the combined
            // sources by v8, which follows.
        }
        m.registerMigration("v8-merge-kinds") { db in
            // Second brief, step 3. Every metric gets a kind and is merged by it.
            try db.execute(sql: """
                ALTER TABLE measures ADD COLUMN merge_kind TEXT;        -- total, stretch, daily, readings
                ALTER TABLE merged ADD COLUMN category TEXT;            -- a sleep stage or other text value, from the device that owns it
                """)
            if try Int.fetchOne(db, sql: "SELECT count(*) FROM measure_devices") ?? 0 > 0 {
                try Merger.mergeAll(db)
                try Summaries.buildAll(db)
            }
        }
        m.registerMigration("v9-feeds") { db in
            // Third brief, step 1. A folder for each of the four feeds, and every file seen in them
            // with a mark of its contents, so a rewritten file is imported again and an unchanged
            // one is not.
            try db.execute(sql: """
                CREATE TABLE feeds (
                    kind TEXT PRIMARY KEY,              -- records, totals, workouts, mind
                    folder TEXT,
                    data_up_to INTEGER                  -- end of the newest data imported from it
                );
                INSERT INTO feeds (kind) VALUES ('records'), ('totals'), ('workouts'), ('mind');
                CREATE TABLE feed_files (
                    id INTEGER PRIMARY KEY,
                    feed TEXT NOT NULL,
                    path TEXT NOT NULL UNIQUE,
                    size INTEGER NOT NULL,
                    modified REAL NOT NULL,
                    digest TEXT NOT NULL,               -- SHA-256 of the contents when last looked at
                    contents TEXT,                      -- what the file turned out to hold
                    result TEXT NOT NULL,               -- imported, refused, failed, waiting
                    import_id INTEGER,
                    seen_at REAL NOT NULL
                );
                ALTER TABLE imports ADD COLUMN feed TEXT;       -- which feed a feed file belongs to
                ALTER TABLE imports ADD COLUMN reason TEXT;     -- why a file was not imported
                UPDATE imports SET feed = 'records' WHERE kind = 'feed';
                """)
        }
        m.registerMigration("v10-feed-totals") { db in
            // Third brief, step 2. Apple Health's own hourly totals for the eight running totals,
            // from the Totals feed. One row per metric and hour; the newest file's figure wins.
            try db.execute(sql: """
                CREATE TABLE feed_totals (
                    measure_id INTEGER NOT NULL,
                    hour INTEGER NOT NULL,              -- the hour's start, UTC seconds
                    value REAL NOT NULL,                -- in the measure's own unit
                    import_id INTEGER NOT NULL,         -- the file it came from
                    PRIMARY KEY (measure_id, hour)
                ) WITHOUT ROWID;
                """)
        }
        m.registerMigration("v11-feed-workouts-mind") { db in
            // Third brief, step 5. Workouts from the feed carry Health Auto Export's ID and say where
            // they came from; State of Mind entries are kept by their ID.
            try db.execute(sql: """
                ALTER TABLE workouts ADD COLUMN hae_id TEXT;
                ALTER TABLE workouts ADD COLUMN origin TEXT NOT NULL DEFAULT 'import';    -- import or feed
                CREATE UNIQUE INDEX workouts_hae_id ON workouts(hae_id) WHERE hae_id IS NOT NULL;
                CREATE TABLE mind_entries (
                    id TEXT PRIMARY KEY,                -- Health Auto Export's ID
                    kind TEXT NOT NULL,                 -- momentary_emotion or daily_mood
                    start INTEGER NOT NULL,
                    end INTEGER NOT NULL,
                    valence REAL NOT NULL,              -- -1 to 1
                    classification TEXT,
                    labels TEXT,                        -- JSON lists
                    associations TEXT,
                    record_id INTEGER,                  -- its rating in records, as the Mood metric
                    import_id INTEGER NOT NULL
                );
                """)
        }
        m.registerMigration("v12-kept-apart") { db in
            // A source can be kept apart from a metric's merge, as a metric of its own (`KeptApart`).
            try db.execute(sql: """
                ALTER TABLE measures ADD COLUMN parent_id INTEGER;      -- a kept-apart metric: the metric it was taken from
                ALTER TABLE measures ADD COLUMN apart_source INTEGER;   -- and the source it holds
                CREATE TABLE kept_apart (
                    measure_id INTEGER NOT NULL,
                    source_id INTEGER NOT NULL,
                    PRIMARY KEY (measure_id, source_id)
                ) WITHOUT ROWID;
                CREATE TABLE app_state (name TEXT PRIMARY KEY, value TEXT);
                """)
            try KeptApart.sync(db)
            // The metrics the defaults touched are merged again in the background, once the app is
            // open: heart rate alone takes most of a minute.
            try db.execute(sql: "INSERT INTO app_state (name, value) VALUES ('kept_apart_remerge', '1')")
        }
        m.registerMigration("v13-kept-apart-names") { db in
            // A name chosen for a kept-apart metric; null keeps "Metric (Source)".
            try db.execute(sql: "ALTER TABLE kept_apart ADD COLUMN name TEXT")
        }
        m.registerMigration("v14-left-out-and-bands") { db in
            // A source can be left out of one metric altogether (`KeptApart.Use.leftOut`).
            try db.execute(sql: """
                CREATE TABLE left_out (
                    measure_id INTEGER NOT NULL,
                    source_id INTEGER NOT NULL,
                    PRIMARY KEY (measure_id, source_id)
                ) WITHOUT ROWID;
                """)
            // Defaults now go to each fitness band once, by its source's id. A database whose
            // defaults were already set (by name) counts every source it has as done, so nothing
            // the user has chosen changes.
            if try String.fetchOne(db, sql: "SELECT value FROM app_state WHERE name = 'kept_apart_defaults'") != nil {
                let ids = try Int64.fetchAll(db, sql: "SELECT id FROM sources ORDER BY id").map(String.init).joined(separator: ",")
                try db.execute(sql: "UPDATE app_state SET value = ? WHERE name = 'kept_apart_defaults'", arguments: [ids])
            }
            // Bands are told apart by their records: sort the devices again.
            let before = try Int.fetchOne(db, sql: "SELECT count(*) FROM kept_apart") ?? 0
            try Devices.classify(db)
            try KeptApart.sync(db)
            if try Int.fetchOne(db, sql: "SELECT count(*) FROM kept_apart") ?? 0 != before {
                try db.execute(sql: "INSERT OR IGNORE INTO app_state (name, value) VALUES ('kept_apart_remerge', '1')")
            }
        }
        m.registerMigration("v15-source-reviews") { db in
            // Each metric and source the user has confirmed on the sources check (`SourceReview`).
            // Only sources already left out count as confirmed, so the check is shown once on the
            // data already held.
            try db.execute(sql: """
                CREATE TABLE source_reviews (
                    measure_id INTEGER NOT NULL,
                    source_id INTEGER NOT NULL,
                    PRIMARY KEY (measure_id, source_id)
                ) WITHOUT ROWID;
                -- A source used in a metric only on days the sources above it have nothing.
                CREATE TABLE gap_fill (
                    measure_id INTEGER NOT NULL,
                    source_id INTEGER NOT NULL,
                    PRIMARY KEY (measure_id, source_id)
                ) WITHOUT ROWID;
                """)
            // A source the user has already left out of a metric is a choice made: not asked again.
            try db.execute(sql: "INSERT OR IGNORE INTO source_reviews (measure_id, source_id) SELECT measure_id, source_id FROM left_out")
        }
        m.registerMigration("v16-extra-metrics") { db in
            // Apps' nightly extras on sleep records become metrics of their own ("Recovery (WHOOP)").
            let added = try ExtraMetrics.sync(db)
            guard !added.isEmpty else { return }
            let ids = added.map(String.init).joined(separator: ",")
            try db.execute(sql: """
                INSERT INTO measure_devices (measure_id, device_id, record_count, first, last)
                  SELECT measure_id, device_id, count(*), min(start), max(end) FROM records WHERE measure_id IN (\(ids)) GROUP BY measure_id, device_id
                """)
            for id in added {
                try Merger.merge(measureID: id, db)
                try Summaries.build(measureID: id, db)
            }
        }
        m.registerMigration("v17-drop-constant-extras") { db in
            // v16 also made metrics of app settings that never change ("Analysis method (Sleep Cycle)").
            try ExtraMetrics.removeConstant(db)
        }
        return m
    }
}
