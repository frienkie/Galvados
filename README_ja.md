<div align="center">
  <div style="width:200px">
    <img src="images/image.jpeg" alt="Galvados" width="180">
  </div>

<h1>Galvados</h1>

![Status](https://img.shields.io/badge/status-active-brightgreen) ![Platform](https://img.shields.io/badge/platform-macOS-orange) ![Release](https://img.shields.io/github/v/release/frienkie/Galvados) ![Downloads](https://img.shields.io/github/downloads/frienkie/Galvados/total) ![License](https://img.shields.io/github/license/frienkie/Galvados)

<p> <a href="README.md">简体中文</a>| <a href="README_en.md">English</a> | <b>日本語</b> </p>

<h5>macOS 専用に設計されたネイティブ ギャルゲー / ビジュアルノベル ライブラリ＆Wine 実行管理ツール</h5>

名称 <b>Galvados</b> は、フランス・ノルマンディー地方のリンゴのブランデー <b>Calvados</b>（カルヴァドス）に由来し、同時に <b>G</b>algame <b>A</b>pp <b>L</b>ibrary, <b>V</b>inified for <b>A</b>pple <b>D</b>esktop <b>O</b>n <b>S</b>wift の頭字語でもあります

本プロジェクトは <a href="https://github.com/frankea/Whisky"><b>Whisky</b></a> をベースに開発され、macOS におけるビジュアルノベルのプレイおよび管理体験に特化して深くカスタマイズされています

</div>

## 技術スタック

- Swift

- SwiftUI

- AppKit

- Wine / Whisky Runtime & GPTK

- CoreText / フォントメトリクス正規化（`WineCJKFontNormalizer`）

## 主な機能

- 🍷 **ビジュアルノベル向けに最適化された Wine コンテナ（ボトル）** - [Whisky](https://github.com/frankea/Whisky) アーキテクチャをベースに徹底カスタマイズ。macOS で日本語・中国語のギャルゲーを実行する際の定番の課題を専用に最適化し、導入後すぐにプレイ可能
- 📦 **Wine ランタイム内蔵** - 事前設定済みの Wine ランタイムを同梱しているため、煩雑な依存関係の手動構築は不要。初回起動時に素早く環境を初期化可能（現在の Wine ランタイムは 11.0 stable を採用）
- 🚀 **GPTK の外部インポートに対応** - Apple Game Porting Toolkit（GPTK）の外部インポートに対応し、D3DMetal グラフィックスバックエンドを有効化してエンジン互換性をさらに拡張
- ⚙️ **4 種類の Direct3D グラフィックスバックエンド切り替え** - `D3DMetal`、`DXMT`、`DXVK`、`WineD3D` を用途に応じて切り替え可能。モダンな 3D エンジンのパフォーマンスと、古い 2D エンジンの互換性を両立
- 🔍 **スマート実行ファイル認識** - ゲームのメイン実行ファイルを自動でスキャン・判別し、ゲーム関連情報を自動取得
- 🔤 **CJK フォントメトリクスの自動補正** - `WineCJKFontNormalizer` を内蔵し、Windows の組版標準（`tmInternalLeading == 0`）に準拠した独立メトリクスフォントを自動生成。macOS 環境で **AliceSoft** などのビジュアルノベルエンジンを実行する際に長年問題となっていた[文字のはみ出しや見切れ（クリッピング）問題](https://forum.gamer.com.tw/C.php?bsn=60446&snA=2084)を根本的に解決
- 💾 **コンテナ間でのセーブデータ共有** - 各エンジンがよく使用する Documents、Saved Games、AppData などのユーザーディレクトリをホスト macOS 側へ一元的にマッピング。コンテナの切り替えや再構築時にセーブデータを手動で移行・バックアップする手間を削減
- 🔄 **シームレスなコンテナ更新・リフレッシュ** - `WineBottleProvisioning` により、ゲーム起動時にフォントのシンボリックリンクとレジストリマッピングを自動更新。コンテナを削除・再構築することなく既存のセーブデータや設定を保持可能
- 📚 **ネイティブ macOS ゲームライブラリ管理** - SwiftUI で構築された軽量かつ快適な UI で、ローカルのビジュアルノベル作品を一元管理し、素早く起動可能
- 🌏 **日本語・中国語実行環境への対応** - コンテナのロケール（Locale）やフォントマッピングを簡単に管理し、実行ファイルに適したロケールを自動検出して文字化けを解消
- 🎨 **カバーアートや作品情報のカスタマイズ** - ゲームのアイコン、カバー画像、起動オプションを自由に管理でき、洗練されたデスクトップ版ビジュアルノベル本棚を構築可能
- 🛡️ **拡張互換モード（トグルスイッチ）** - Wine 内蔵 `winmm.dll` に不足している旧 Windows 内部エクスポートシンボルを自動補完し、グラフィックスラッパーによるフックでフルスクリーン時の無応答問題を解消
- 🧩 **必要ランタイムの自動検出（トグルスイッチ）** - ゲームに不足している DLL やランタイムをワンクリックで自動検出し、Winetricks を呼び出して一括導入。エラーの手動調査や環境構築の手間を大幅に軽減
- 🔊 **オーディオ転送スイッチ（実験的機能）** - Wine のオーディオストリームを自動でフック・転送してシステムのデフォルト出力先にリアルタイム追従させ、スリープ復帰後に音声が内蔵スピーカーに固定されてしまう問題を完全に解決（録音権限を要求します。修正原理は [Crossover-sleep-Audio-fix](https://github.com/frienkie/Crossover-Sleep-Audio-fix) に由来）
- 🖥️ **仮想解像度切り替えスイッチ（実験的機能）** - ネイティブの EmulateModeset を有効化して低解像度切り替えを仮想化し、自動で等比拡大を行うことで、フルスクリーン時に画面左上へ縮小表示される現象やマウス座標ズレを解消（既知の問題があり、上流の Wine による修正待ち）
- ✨ **リアルタイム超解像** - コンテナ設定から標準・ネイティブ Retina・超解像の 3 つの表示モードを切り替え可能。MetalFX・Anime4K・ACNet の各アルゴリズムを内蔵しており、古い作品や低解像度の立ち絵も Retina ディスプレイでよりくっきり表示でき、プレイ中のリアルタイム切り替えや左上 HUD での FPS 表示にも対応（画面収録権限が必要）

### グラフィックスバックエンド比較（実行モード）

| グラフィックスバックエンド | 変換パス | 主な対応バージョン | 特徴と推奨シーン |
| :--- | :--- | :--- | :--- |
| **D3DMetal** | Direct3D → Metal | DX11 / DX12 | Apple GPTK 公式変換レイヤー（GPTK の外部インポートが必要）。次世代 DX11/12 エンジン作品に最適（最高効率） |
| **DXMT** | Direct3D → Metal | DX10 / DX11 | オープンソースの Metal ネイティブ変換レイヤー。Vulkan のオーバーヘッドを回避し軽量かつ高効率。Unity やモダンな DX11 ビジュアルノベルエンジンに最適 |
| **DXVK** | Direct3D → Vulkan | DX8 / DX9 / DX10 / DX11 | 成熟したエコシステムとバランスの取れた互換性。多くの中後期 DX9〜DX11 定番エンジン作品に最適 |
| **WineD3D** | Direct3D → OpenGL | DirectDraw / DX1〜DX11 | Wine ネイティブ内蔵バックエンドで旧バージョン API の網羅性が最も高い。初期の古い 2D エンジンや、他バックエンドで画面が真っ暗・描画乱れが起きる際のフォールバックとして推奨 |

### コンテナ間グローバルセーブデータマッピング（Shared SaveData）

従来の Wine コンテナ（ボトル）では、ゲームのセーブデータが各コンテナ独立の仮想ドライブ `drive_c` 内に分散して保存されるため、コンテナ間でセーブデータが隔離されていました。Galvados v1.1.0 では**統一セーブデータディレクトリマッピング**に対応し、各エンジンが使用する一般的なギャルゲーのセーブディレクトリを macOS ホスト上の単一パスへ集約することで、一度の設定による全コンテナ共有と安全なバックアップを実現しています。
デフォルトでは以下のセーブディレクトリが macOS ホストの `~/Library/Application Support/Galvados/SharedSaves/` に集約マッピングされます（パスのカスタム変更にも対応）。

| Windows コンテナ内ディレクトリ | 主な対象エンジン / 用途 |
| :--- | :--- |
| `Documents` | 大多数の商業ギャルゲーのデフォルトセーブディレクトリ |
| `Saved Games` | 一部の Artemis、吉里吉里（KiriKiri）、CatSystem2、モダンなクロスプラットフォーム AVG |
| `AppData / Roaming` | Ren'Py、Artemis、ティラノスクリプト（TyranoScript）、NScripter などの主要エンジン |
| `AppData / Local` | WebView ベースで開発されたビジュアルノベル |
| `AppData / LocalLow` | Unity エンジンで制作されたビジュアルノベル |
| `ProgramData`（任意トグル） | グローバルなアンロック情報やアクティベーション情報を共有ディレクトリに書き込む一部の古い作品 |

### 🛡️ 拡張互換モード

`winmm.dll` のハイジャック（インジェクション）に依存する一部の翻訳パッチや MOD パッチ（AheadLib で生成されたプロキシライブラリなど）は、初期化時（`DllMain`）に `GetSystemDirectory` 経由でコンテナのシステムディレクトリにあるオリジナルの `winmm.dll` を読み込み、そのエクスポートテーブルに対して個別に `GetProcAddress` による非 NULL チェックを実行します。

しかし、現行の Wine ランタイムに内蔵されている 32/64 ビット版 `winmm.dll` は通常のマルチメディア API 186 個のみをエクスポートしており、`NotifyCallbackData` や `WOW32DriverCallback`、`mci32Message` といった初期 Windows 内部／WOW32 レガシーシンボルが欠落しているため、パッチの自己検証が失敗してダイアログ表示後にプロセスが強制終了してしまいます。

**拡張互換モード**を有効にすると、Galvados はネイティブのマルチメディア機能を完全に維持したまま、これらのレガシー内部エクスポートシンボルを透過的に補完します：
* **パッチ改変不要でそのまま動作**：サードパーティ製の翻訳パッチや MOD に対して、バイナリ編集（Hex パッチ）やプロキシ DLL の再ビルドを行う必要がありません。
* **コンテナ単位でのオンデマンド分離**：チェックを有効にしたコンテナ内でのみ適用されるため、互換パッチを必要としない他のゲーム環境に影響を与えません。

### ✨ 画面の超解像

昔のビジュアルノベルは元の解像度が低め（800×600 や 1280×720 など）の作品が多く、Mac の Retina ディスプレイでそのまま拡大するとぼやけがちです。コンテナ設定の「表示モード」で**超解像**を選ぶと、Galvados がゲーム画面をリアルタイムで 2 倍にくっきり拡大します。どのグラフィックスバックエンドや古い 2D 作品でもそのまま利用できます（初回利用時は macOS の「画面収録」権限が必要です）。

| アルゴリズム | 見た目の傾向とおすすめシーン |
| :--- | :--- |
| **MetalFX Spatial** | Apple 純正の高速処理で動作が軽く、自然な仕上がり。普段使いにおすすめ |
| **Anime4K** | アニメ調の線画やイラスト向けに調整されており、立ち絵の輪郭がシャープに。多くのビジュアルノベルに最適 |
| **ACNet** | ノイズを抑えつつ細部をなめらかに補完。年代が古め・低解像度の作品におすすめ |

ゲーム起動中でもアルゴリズムを切り替えてリアルタイムに見比べることができ、**超解像 HUD を表示**をオンにすれば画面左上で現在のアルゴリズム・出力解像度・リアルタイム FPS も確認できます。

## スクリーンショット

![ホーム画面](images/homepage.png)
![ゲーム詳細](images/gamepage.png)
![設定](images/setting.png)

## インストールと使い方

### システム要件

- **OS**：macOS 26.0 以降
- **プロセッサ**：Apple Silicon（M1 以降）

### インストール手順

1. [Releases](https://github.com/frienkie/Galvados/releases) から最新版の `Galvados.dmg`（または `.zip`）をダウンロードします。
2. `Galvados.app` を「アプリケーション（Applications）」フォルダにドラッグ＆ドロップします。
3. 開発者公証（Notarization）がないことにより macOS のセキュリティ警告で起動がブロックされる場合は、ターミナルで以下のコマンドを実行して検疫属性を解除してから再度起動してください：
   ```bash
   xattr -cr /Applications/Galvados.app
   ```

## 開発とコントリビュート

Issue の報告、機能提案、Pull Request を歓迎します。特定のエンジン（吉里吉里 / KiriKiri、BGI、AdvHD など）で互換性やフォント描画の問題が発生した場合は、ゲームタイトル、エンジン種別、診断ログを添えてフィードバックをお寄せください。

## 拡張互換モードの仕組み

#### 一、WinMM デュアルモジュール互換フォワーディングブリッジ

`winmm.dll` のハイジャックインジェクションを利用する多くの翻訳パッチや MOD パッチ（AheadLib で生成されたプロキシライブラリなど）は、`DllMain` 初期化フェーズで `GetSystemDirectory` を使ってコンテナのシステムディレクトリから `winmm.dll` をロードし、エクスポートテーブルの各関数に対して `GetProcAddress` による非 NULL 検証を行います。

ところが、標準の Wine ランタイムに内蔵された 32/64 ビット版 `winmm.dll` は一般的なマルチメディア API 186 個しかエクスポートしておらず、`GetDriverModuleHandle` と `OpenDriver` の間にある `NotifyCallbackData` が欠落しているほか、`WOW32DriverCallback` や `mci32Message` など 13 個以上の初期 Windows 内部／WOW32 レガシーシンボルもエクスポートされていないため、パッチの自己検証が失敗して警告ダイアログを出しプロセスが終了してしまいます。

**拡張互換モード**を有効にすると、Galvados はクローズドソースの外部 Windows システムファイルを一切導入することなく、**内蔵の PE フォワーディングブリッジ**によってこの問題を根本的に解決しつつ、macOS CoreAudio ネイティブ音声サポートを 100% 維持します：

* **ネイティブエンジンのコピー（`winmb.dll`）**：Wine ランタイム内蔵の 32/64 ビット版 `winmm.dll` を複製して同一文字数で `winmb.dll` にリネーム（PE エクスポートテーブル内のモジュール名も同期修正）し、コンテナの `syswow64` および `system32` ディレクトリへ配置します。
* **極小ネイティブ PE ブリッジライブラリ（`winmm.dll`、約 4 KB）**：`Wine builtin DLL` マーカーを含まないオープンソースの Native PE ブリッジモジュールをコンテナのシステムディレクトリに生成し、API 呼び出しを振り分けます：
  * **186 個の標準マルチメディア関数**：PE エクスポートフォワーダー（Export Forwarder、例：`winmb.timeGetTime`、`winmb.waveOutOpen`）を介してオーバーヘッドゼロで `winmb.dll` へ直接転送し、BGM・ボイス・効果音が 100% macOS CoreAudio ネイティブ経路を通るようにして音飛びや無音を防止します。
  * **`NotifyCallbackData` および 13 個以上のレガシーシンボル**：ブリッジモジュール内の安全な空スタブ（Stub、常に `0` を返却）へ誘導し、パッチ側の `GetProcAddress` による全シンボル検証を一発で通過させます。

##### ロード経路の全体像（グローバル設定 `winmm=n,b` オーバーライド併用時）

```mermaid
flowchart TD
    A["Game.exe 起動"] --> B["ゲームディレクトリ内の翻訳 / MOD パッチ winmm.dll をロード"]
    B --> C["パッチが LoadLibrary(#quot;C:\\windows\\system32\\winmm.dll#quot;) を呼び出し"]
    C --> D["コンテナのシステムディレクトリにある 4 KB ブリッジ版 winmm.dll にヒット"]
    D -->|NotifyCallbackData 等のレガシーシンボル検証| E["安全な空スタブが 0 を返却（検証通過）"]
    D -->|実際のマルチメディア・音声 API 呼び出し| F["エクスポートテーブル経由で winmb.dll へ転送（Wine CoreAudio で正常出力）"]
```

---

#### 二、旧式 2D / Direct3D 8・9 エンジンのフルスクリーン無応答修正

一部の古い 2D エンジン（Majiro エンジンや同時期の DirectDraw / Direct3D 8・9 依存作品など）は、Wine 上でフルスクリーンへ切り替えた際にマウスやキーボードが反応しなくなることがあります。これは主にゲーム側が**排他フルスクリーン（Exclusive Fullscreen）や解像度変更 API** を呼び出すことで、Wine のウィンドウドライバ（macOS の `winemac.drv` など）が入力フォーカスを失う、あるいはレンダーサーフェス切り替え時にフリーズすることが原因です。

こうした作品に対しては、グラフィックスラッパーで古い DirectDraw / D3D8・9 の呼び出しをフックし、モダンなボーダーレスフルスクリーンへ変換します：

1. **DirectDraw 対応ゲーム：`cnc-ddraw` を使用**
   * `cnc-ddraw` の `ddraw.dll` と `ddraw.ini` をダウンロードし、ゲームのメイン実行ファイル（`.exe`）と同じディレクトリに配置します。
   * `winecfg` の **ライブラリ（Libraries）** タブで `ddraw` のオーバーライドを追加し、**ネイティブ、それからビルトイン（Native, then Builtin）** に設定します。
   * これにより排他フルスクリーンが自動的にモダンなボーダーレスウィンドウへ変換され、バイリニア補間や整数スケーリングにも対応します。
2. **Direct3D 8/9 対応ゲーム：`DxWrapper` を使用**
   * 拡張互換モード（Enhanced Compatibility Mode）では、静的インポートの解析結果に基づき、適切な x86 スタブおよび DxWrapper 設定ファイルを承認のうえインストールできます。

### ローカルビルド・開発手順

最新版の [Xcode](https://developer.apple.com/xcode/) と対応バージョンの macOS SDK を用意してください。

1. リポジトリをクローン：
   ```bash
   git clone https://github.com/frienkie/Galvados.git
   cd Galvados
   ```
2. Xcode でプロジェクトファイルを開く：
   ```bash
   open Galvados.xcodeproj
   ```
3. Xcode で `Galvados` Scheme を選択し、`Command + R` を押してビルドおよび実行します。

## 謝辞

- **[Whisky (frankea/Whisky)](https://github.com/frankea/Whisky)** - 本プロジェクトの直接的な開発基盤であり、macOS ネイティブの Swift + Wine アーキテクチャおよびランタイムサポートを提供

- **[WineHQ](https://www.winehq.org/)** - Unix 系 OS 上で Windows アプリケーションを動作させるコア互換レイヤーを提供

- **[DXMT](https://github.com/3Shain/dxmt)** / **[DXVK](https://github.com/doitsujin/dxvk)** - オープンソースの Direct3D グラフィックス変換レイヤーを提供

- **[Anime4K](https://github.com/bloc97/Anime4K)** / **[ACNetGLSL](https://github.com/TianZerL/ACNetGLSL)** - オープンソースのアニメ向けリアルタイム超解像シェーダーおよびモデル重みを提供

- **[VNDB](https://vndb.org/)** / **[Bangumi](https://bangumi.tv/)** - ビジュアルノベルコミュニティおよびメタデータエコシステム

macOS におけるゲーム互換レイヤーおよび CJK フォント描画の調査・改善に貢献してくださったオープンソースコミュニティの皆様に心より感謝申し上げます！

## ライセンス

本プロジェクトは [Whisky](https://github.com/frankea/Whisky) をベースに開発されており、**[GNU General Public License v3.0 (GPL-3.0)](LICENSE)** オープンソースライセンスに従います。

- サードパーティ製オープンソースコンポーネント（Wine、DXMT、DXVK など）はそれぞれのオープンソースライセンス（LGPL-2.1、MIT、zlib/libpng など）に従い、著作権は各原作者に帰属します。
- 本プロジェクトには Apple Game Porting Toolkit（GPTK / D3DMetal）のプロプライエタリファイルは**一切含まれておらず、再配布も行いません**。関連機能を利用する場合は、ユーザーご自身で Apple 公式チャネルから入手し、ローカルでインポートしてご使用ください。
- 本プロジェクトにはゲームファイルは**一切含まれておらず、配布も行いません**。ゲーム本体はユーザーご自身で正規の販売チャネルから購入・ダウンロードしてください。

## Star 履歴

<a href="https://www.star-history.com/?repos=frienkie%2FGalvados&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=frienkie/Galvados&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=frienkie/Galvados&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=frienkie/Galvados&type=date&legend=top-left" />
 </picture>
</a>
