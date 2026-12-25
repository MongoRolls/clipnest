import Foundation

extension HistoryStore {
    /// 复用拖动区间已有的顺位范围。旧数据可能有空位或并列顺位，并列时需要按内存列表重新编号。
    func shiftFavoriteRanks(from source: Int, to target: Int) throws -> Bool {
        let rankSQL = "SELECT favorite_rank FROM records WHERE id=? AND favorite_rank IS NOT NULL"
        guard let start = try db.int64(rankSQL, [.text(favorites[source].id)]),
              let end = try db.int64(rankSQL, [.text(favorites[target].id)]),
              start != end, (start < end) == (source < target) else { return false }
        let bounds: [HistoryDatabase.Value] = [.integer(min(start, end)), .integer(max(start, end))]
        let count = try db.int64("""
            SELECT CASE WHEN count(*) = count(DISTINCT favorite_rank) THEN count(*) ELSE 0 END
            FROM records WHERE favorite_rank BETWEEN ? AND ?
            """, bounds)
        guard count == Int64(abs(target - source) + 1) else { return false }

        // 源项占据目标的原顺位，区间内其余项朝空出的位置移动一格，区间外不变。
        try db.write("""
            UPDATE records SET favorite_rank =
                CASE WHEN favorite_rank = ? THEN ? ELSE favorite_rank + ? END
            WHERE favorite_rank BETWEEN ? AND ?
            """, [.integer(start), .integer(end), .integer(start < end ? -1 : 1)] + bounds)
        return true
    }
}
