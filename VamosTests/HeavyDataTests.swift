import Testing

/// 重いデータの試験（壊れ方の表、操作のファズ、極端な大きさ、データを失う道の回帰）をまとめ、1 つずつ順に流す。
/// どれもメインで長く動くので、並べて流すと、ほかのテストの待ち（WebKit の読み込み、確認の画面のボタン）が期限を過ぎる
@Suite(.serialized) enum HeavyDataTests {}
