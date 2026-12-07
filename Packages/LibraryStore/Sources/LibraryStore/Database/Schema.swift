import GRDB

/// The cache's schema. Every row belongs to one server; items are unique by (serverID, key).
///
/// It is a cache, so a database written by a newer app version (unknown migrations) or a damaged
/// file is deleted and rebuilt rather than migrated (`LibraryStore.open`).
enum Schema {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1", migrate: v1)
        migrator.registerMigration("v2-search-titles", migrate: v2)
        migrator.registerMigration("v3-playlists", migrate: v3)
        migrator.registerMigration("v4-playlist-entries-saved", migrate: v4)
        return migrator
    }

    /// Whether a playlist's entries are known gets its own column: `editedAt` is also set by a
    /// rename or a new picture, which says nothing about the entries.
    private static func v4(_ db: Database) throws {
        try db.execute(sql: """
            -- When the entries were last saved, fetched or edited here. NULL: never known (show a
            -- placeholder and fetch them), unlike a playlist known to be empty.
            ALTER TABLE playlist ADD COLUMN entriesSavedAt DATETIME;
            UPDATE playlist SET entriesSavedAt = entriesFetchedAt;
            UPDATE playlist SET entriesSavedAt = editedAt
                WHERE entriesSavedAt IS NULL AND id IN (SELECT playlistID FROM playlistEntry);
            """)
    }

    /// Each server's playlists and their entries (decisions.md, "Playlists: the local copy").
    private static func v3(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE playlist (
                id INTEGER PRIMARY KEY,
                serverID TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
                key TEXT NOT NULL,
                kind TEXT NOT NULL,
                isSmart BOOLEAN NOT NULL,
                -- Folded title, for A–Z.
                sortKey TEXT NOT NULL,
                addedAt DATETIME,
                -- The server's, for ordering by most recent change.
                updatedAt DATETIME,
                -- The server's last play (other apps), and the last play started here.
                lastPlayedAt DATETIME,
                playedHereAt DATETIME,
                -- The server's updatedAt, item count and duration when the entries were last fetched:
                -- a listing that differs in any of them has changed. NULL entriesUpdatedAt with
                -- entriesFetchedAt NULL: the entries were never fetched.
                entriesUpdatedAt DATETIME,
                entriesItemCount INTEGER,
                entriesDuration REAL,
                entriesFetchedAt DATETIME,
                -- When an edit made here was last saved (device clock): a fetch that started
                -- before it doesn't overwrite it.
                editedAt DATETIME,
                -- The whole Playlist as JSON: what queries return.
                payload BLOB NOT NULL,
                UNIQUE (serverID, key)
            );

            CREATE TABLE playlistEntry (
                playlistID INTEGER NOT NULL REFERENCES playlist(id) ON DELETE CASCADE,
                position INTEGER NOT NULL,
                entryKey TEXT NOT NULL,
                -- The item's key on the playlist's server, for "which playlists hold this song".
                itemKey TEXT NOT NULL,
                -- The entry's MediaItem as the playlist listing gave it, so entries that aren't in
                -- the item table (a video playlist's episodes) still play.
                payload BLOB NOT NULL,
                PRIMARY KEY (playlistID, position)
            ) WITHOUT ROWID;
            CREATE INDEX playlistEntry_item ON playlistEntry(itemKey);
            """)
    }

    /// Search covers titles only (movies, shows, artists, albums, tracks): episodes and seasons
    /// leave the index, where they were 90% of the rows of a big TV library and slowed every
    /// search (decisions.md).
    private static func v2(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM itemSearch WHERE rowid IN (SELECT id FROM item WHERE type NOT IN (\(SearchText.indexedTypeList)));
            INSERT INTO itemSearch (itemSearch) VALUES ('optimize');
            """)
    }

    private static func v1(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE server (
                id TEXT PRIMARY KEY NOT NULL,
                lastSyncedAt DATETIME
            );

            CREATE TABLE library (
                id INTEGER PRIMARY KEY,
                serverID TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
                key TEXT NOT NULL,
                title TEXT NOT NULL,
                type TEXT NOT NULL,
                updatedAt DATETIME,
                position INTEGER NOT NULL,
                UNIQUE (serverID, key)
            );

            -- Progress of syncing one item type of one library.
            CREATE TABLE syncState (
                libraryID INTEGER NOT NULL REFERENCES library(id) ON DELETE CASCADE,
                itemType TEXT NOT NULL,
                -- Latest change time seen, in the server's clock: the next incremental sync asks for
                -- changes at or after it, so device clock skew can't make us miss any.
                highWaterMark DATETIME,
                lastFullSyncAt DATETIME,
                PRIMARY KEY (libraryID, itemType)
            ) WITHOUT ROWID;

            CREATE TABLE item (
                id INTEGER PRIMARY KEY,
                serverID TEXT NOT NULL,
                key TEXT NOT NULL,
                libraryID INTEGER NOT NULL REFERENCES library(id) ON DELETE CASCADE,
                type TEXT NOT NULL,
                title TEXT NOT NULL,
                -- Folded (case and diacritics) sort title, for ordering and short searches.
                sortKey TEXT NOT NULL,
                year INTEGER,
                releaseDate TEXT,
                duration REAL,
                addedAt DATETIME,
                updatedAt DATETIME,
                criticRating REAL,
                audienceRating REAL,
                contentRating TEXT,
                -- Watch state, kept in columns so it can change without rewriting the payload.
                playCount INTEGER,
                resumePosition REAL,
                lastPlayedAt DATETIME,
                leafCount INTEGER,
                viewedLeafCount INTEGER,
                itemIndex INTEGER,
                parentIndex INTEGER,
                parentKey TEXT,
                grandparentKey TEXT,
                -- The whole MediaItem as JSON: what queries return.
                payload BLOB NOT NULL,
                UNIQUE (serverID, key)
            );
            CREATE INDEX item_library ON item(libraryID, type, sortKey);
            CREATE INDEX item_type ON item(type, sortKey);
            CREATE INDEX item_added ON item(addedAt);
            CREATE INDEX item_parent ON item(serverID, parentKey, itemIndex);
            CREATE INDEX item_grandparent ON item(serverID, grandparentKey);

            CREATE TABLE genre (
                id INTEGER PRIMARY KEY,
                name TEXT NOT NULL UNIQUE COLLATE NOCASE
            );
            CREATE TABLE itemGenre (
                itemID INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                genreID INTEGER NOT NULL REFERENCES genre(id) ON DELETE CASCADE,
                PRIMARY KEY (itemID, genreID)
            ) WITHOUT ROWID;
            CREATE INDEX itemGenre_genre ON itemGenre(genreID);

            CREATE TABLE person (
                id INTEGER PRIMARY KEY,
                name TEXT NOT NULL UNIQUE COLLATE NOCASE
            );
            -- Cast, directors and writers. `character` is the role played, for cast.
            CREATE TABLE credit (
                itemID INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                personID INTEGER NOT NULL REFERENCES person(id) ON DELETE CASCADE,
                kind TEXT NOT NULL,
                position INTEGER NOT NULL,
                character TEXT,
                PRIMARY KEY (itemID, kind, position)
            ) WITHOUT ROWID;
            CREATE INDEX credit_person ON credit(personID);

            -- Collections are per server: two servers' "Marvel" collections are different collections.
            CREATE TABLE collection (
                id INTEGER PRIMARY KEY,
                serverID TEXT NOT NULL REFERENCES server(id) ON DELETE CASCADE,
                title TEXT NOT NULL COLLATE NOCASE,
                UNIQUE (serverID, title)
            );
            CREATE TABLE itemCollection (
                itemID INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                collectionID INTEGER NOT NULL REFERENCES collection(id) ON DELETE CASCADE,
                PRIMARY KEY (itemID, collectionID)
            ) WITHOUT ROWID;
            CREATE INDEX itemCollection_collection ON itemCollection(collectionID);

            CREATE TABLE mediaVersion (
                itemID INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                versionKey TEXT NOT NULL,
                width INTEGER,
                height INTEGER,
                resolution TEXT,
                container TEXT,
                videoCodec TEXT,
                audioCodec TEXT,
                audioChannels INTEGER,
                bitrate INTEGER,
                dynamicRange TEXT,
                dolbyVisionProfile INTEGER,
                isAtmos BOOLEAN NOT NULL,
                PRIMARY KEY (itemID, versionKey)
            ) WITHOUT ROWID;

            -- Catalogue IDs, for finding the same title on other servers.
            CREATE TABLE externalID (
                itemID INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                provider TEXT NOT NULL,
                value TEXT NOT NULL,
                PRIMARY KEY (itemID, provider, value)
            ) WITHOUT ROWID;
            CREATE INDEX externalID_value ON externalID(provider, value);

            -- Full-text search. Trigram tokens match any part of a word ("atri" finds "The Matrix").
            -- Text is folded before indexing (see SearchText), because the system SQLite's trigram
            -- tokenizer can't remove diacritics. rowid = item.id.
            CREATE VIRTUAL TABLE itemSearch USING fts5(title, originalTitle, people, summary, tokenize = 'trigram');
            CREATE TRIGGER item_deleted AFTER DELETE ON item BEGIN
                DELETE FROM itemSearch WHERE rowid = old.id;
            END;
            """)
    }
}
