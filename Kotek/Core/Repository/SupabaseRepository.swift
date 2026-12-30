//
//  SupabaseRepository.swift
//  Kotek
//
//  Core repository struct providing raw create, read, update, delete operations
//  against Supabase.
//

import Foundation
import os
import Supabase

nonisolated struct SupabaseRepository {
    let client: SupabaseClient

    /// Whether `userID()` may make a guest when nobody is signed in: only
    /// while the player is one, and not once they are being deleted. A sync
    /// still under way would otherwise find no session, make a new guest and
    /// upload to it what was just deleted; and an account whose session was
    /// lost would carry on as an empty guest. A lock, so every copy of this
    /// struct shares the one answer.
    private let guestsAllowed = OSAllocatedUnfairLock(initialState: false)

    init() {
        client = Self.defaultClient()
    }

    init(client: SupabaseClient) {
        self.client = client
    }

    static func defaultClient() -> SupabaseClient {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let urlString = info["SupabaseURL"] as? String,
              let url = URL(string: urlString), url.host() != nil,
              let key = info["SupabasePublishableKey"] as? String,
              !key.isEmpty, !key.hasPrefix("YOUR_")
        else {
            fatalError(
                "Supabase is not configured: set SUPABASE_URL and SUPABASE_PUBLISHABLE_KEY in Config.xcconfig (see Config.xcconfig.template)."
            )
        }
        return SupabaseClient(
            supabaseURL: url,
            supabaseKey: key,
            options: SupabaseClientOptions(
                auth: .init(emitLocalSessionAsInitialSession: true)
            )
        )
    }

    // MARK: - Auth

    /// Nobody is signed in, and this is no time to make a guest.
    struct SignedOut: Error {}

    func allowGuests(_ allowed: Bool) {
        guestsAllowed.withLock { $0 = allowed }
    }

    func userID() async throws -> UUID {
        if client.auth.currentSession != nil {
            return try await client.auth.session.user.id
        }
        guard guestsAllowed.withLock({ $0 }) else { throw SignedOut() }
        let guest = try await client.auth.signInAnonymously().user.id
        // Asked for before a deletion, answered after it, as a slow network
        // can: that guest is not wanted any more either.
        guard guestsAllowed.withLock({ $0 }) else {
            if client.auth.currentUser?.id == guest {
                try? await client.auth.signOut(scope: .local)
            }
            throw SignedOut()
        }
        return guest
    }

    // MARK: - Create

    func create(_ value: some Encodable & Sendable, in table: String) async throws {
        try await client.from(table).insert(value).execute()
    }

    func create(_ values: [some Encodable & Sendable], in table: String) async throws {
        guard !values.isEmpty else { return }
        try await client.from(table).insert(values).execute()
    }

    // MARK: - Read

    func read<T: Decodable & Sendable>(from table: String) async throws -> [T] {
        try await client.from(table).select().execute().value
    }

    func read<T: Decodable & Sendable>(
        from table: String,
        matching column: String,
        in values: [some PostgrestFilterValue]
    ) async throws -> [T] {
        guard !values.isEmpty else { return [] }
        let filterValues: [any PostgrestFilterValue] = values.map { $0 as any PostgrestFilterValue }
        return try await client.from(table).select().in(column, values: filterValues).execute().value
    }

    func read<T: Decodable & Sendable>(
        from table: String,
        matching column: String,
        equals value: some PostgrestFilterValue
    ) async throws -> [T] {
        try await client.from(table).select().eq(column, value: value).execute().value
    }

    func read<T: Decodable & Sendable>(
        from table: String,
        columns: String,
        matching column: String,
        equals value: some PostgrestFilterValue
    ) async throws -> [T] {
        try await client.from(table).select(columns).eq(column, value: value).execute().value
    }

    func read<T: Decodable & Sendable>(
        from table: String,
        matching column: String,
        equals value: some PostgrestFilterValue,
        newestFirstBy orderColumn: String,
        limit: Int
    ) async throws -> [T] {
        try await client.from(table)
            .select()
            .eq(column, value: value)
            .order(orderColumn, ascending: false)
            .limit(limit)
            .execute()
            .value
    }

    // MARK: - Update

    func update(
        _ value: some Encodable & Sendable,
        in table: String,
        matching column: String,
        equals filterValue: some PostgrestFilterValue
    ) async throws {
        try await client.from(table).update(value).eq(column, value: filterValue).execute()
    }

    // MARK: - Delete

    func delete(
        from table: String,
        matching column: String,
        equals value: some PostgrestFilterValue
    ) async throws {
        try await client.from(table).delete().eq(column, value: value).execute()
    }

    func delete(
        from table: String,
        matching column1: String,
        equals value1: some PostgrestFilterValue,
        andColumn column2: String,
        gte value2: some PostgrestFilterValue
    ) async throws {
        try await client.from(table)
            .delete()
            .eq(column1, value: value1)
            .gte(column2, value: value2)
            .execute()
    }

    // MARK: - RPC

    /// A Postgres function, for what row-level security keeps the tables
    /// themselves from doing — see the kotekan share migration.
    func call<T: Decodable & Sendable>(_ function: String, params: some Encodable & Sendable) async throws -> T {
        try await client.rpc(function, params: params).execute().value
    }

    // MARK: - Upsert

    func upsert(_ value: some Encodable & Sendable, in table: String) async throws {
        try await client.from(table).upsert(value).execute()
    }

    /// Insert or update on a unique key other than the primary one, and hand
    /// back the row as stored — for a row whose id the server assigns.
    func upsert<T: Decodable & Sendable>(
        _ value: some Encodable & Sendable,
        in table: String,
        onConflict: String
    ) async throws -> T {
        try await client.from(table)
            .upsert(value, onConflict: onConflict)
            .select()
            .single()
            .execute()
            .value
    }

    func upsert(_ values: [some Encodable & Sendable], in table: String) async throws {
        guard !values.isEmpty else { return }
        try await client.from(table).upsert(values).execute()
    }
}
