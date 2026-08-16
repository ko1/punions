# GC ページ粒度 16KB 試作（P3 の (1)）

接続あたり 500KB の 88% が GC ヒープページだと分かったので、
`HEAP_PAGE_ALIGN_LOG=14`（= `HEAP_PAGE_SIZE` 64KB → 16KB）で試した記録。

## ビルド

- 作業場: `/home/ko1/ruby/src/wt-page16`（detached @ 65443ec2a4 = mnfix 系 master）
- 構成: `cppflags="-DHEAP_PAGE_ALIGN_LOG=14"`、install prefix `/home/ko1/ruby/install/page16`
- 比較対象: `/home/ko1/ruby/install/mnfixrel`（同 commit・既定 64KB）
- 健全性: btest 2065 PASS。`GC::INTERNAL_CONSTANTS` = `HEAP_PAGE_SIZE: 16384, HEAP_COUNT: 12`
- 測定スクリプト: `page16_test.sh`（サーバ = punicorn 1 プロセス・`RUBY_MAX_CPU=8`・`taskset -c 0-7`）

## 確定した結果（メモリ）

保持している idle keep-alive 接続数 N に対する punicorn の PSS:

| N | 64KB | 16KB | 比 |
|---|---|---|---|
| 0 | 267MB | 254MB | 1.05 |
| 500 | 270MB | 103MB | 2.6 |
| 2,000 | 1,020MB | 337MB | 3.0 |
| 5,000 | 2,520MB | 814MB | **3.1** |

内訳（`ractor_pages.rb` で Ractor ごとのページ枚数を数えたもの）:

| | 64KB | 16KB |
|---|---|---|
| 何もしない Ractor | 4 ページ = 256KB | 4 ページ = 64KB |
| 1 リクエスト相当の Ractor | 7 ページ = 448KB | 10 ページ = 160KB |
| 空 Ractor の RSS 床値 | 101KB | 51KB |

機序どおり。Ractor は専用ヒープなので触った size pool ごとに最低 1 ページを抱え、
その 1 ページの値段が 4 分の 1 になる。ページ枚数は 7 → 10 に増えるが（粒度が細かい
ぶん実需に沿う）、総バイト数は 3 分の 1 弱になる。

VMA 数は変わらない（5,000 接続時 15,310 対 15,314）。ページ本体は
まとめて mmap されるため、粒度を変えてもカーネル側の VMA/フォルトは増えない
（フォルト数はむしろ 645k → 209k に減る = 触るバイト数が減っている）。

## 未確定（時間性能）

**この夜の p99・rps はすべて破棄**。裏で別セッションの `bootstraptest` が回っており
（load average 3.2〜4.7、8 コア機）、同じ条件の測定が回ごとに逆転した:

| 測定 | 64KB p99 | 16KB p99 |
|---|---|---|
| 1〜3 回目（N=5000） | 1.42〜2.04ms | 32.1〜34.0ms |
| 4 回目（N=5000） | 1.82ms | 14.13ms |
| 5 回目（N=5000） | **140.23ms** | **1.00ms** |

符号が逆転する = 測っていたのは同居負荷。`page16_test.sh` に汚染ガード
（`wait_quiet`・holders_test.sh と同じもの。foreign 数もログに残す）を追加したので、
**機械が静かなときに `page16_test.sh` を回し直すこと**。それまで
「16KB は tail が悪い」も「良い」も主張しない。

なお汚染下でも rps は両ビルドとも 45〜49k で差が出ていない（N=5000）。
スループット同等という見立て自体は複数回で安定しているが、これも再測で確認する。

## 潰した仮説（再測でも見なくてよいもの）

- **ローカル自動 GC**: 16KB のほうが *速い*（0.306〜0.310 対 0.785〜0.845 ms/GC）。
  どちらも待機 Ractor 数に対して横ばい。
- **グローバル GC**: `GC.start` @ 5,000 Ractor で 6.23ms（16KB）対 6.68ms（64KB）。差なし。
- **mmap/VMA/ページフォルト**: 上記のとおり増えない。
- **`global_page_index_insert` の memmove**（`gc/default/default.c:2227`。総ページ数に
  線形で `page_pool.lock` 保持）: 疑ったが CPU プロファイルに出ない（memmove 0.06%）。
  ページ確保頻度が上がる構成なので理屈としては残るが、この負荷では効いていない。

## 次

1. 静穏時に `page16_test.sh` を回す（0/500/2000/5000 × 3 反復）。
2. 時間性能が同等なら、次は「Ractor 用だけページを小さくする」か
   「size pool ごとの初回ページを小さく始めて必要なら大きくする」かの設計に進む。
   全体を 16KB 固定にするのは thread 型アプリの局所性を悪くする恐れがあり、別途評価が要る。
