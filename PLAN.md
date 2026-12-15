# ArchLens — Plan (v0.2)

> **Durum (2026-12-15):** İlk sürümün ana parçaları çalışıyor: harita, ekran geçişleri, değişiklik etkisi, giriş turu. Eksikler ve sıradaki adımlar [en altta](#durum). Aradaki bölümler ilk plandır; değişen kararlar orada yazılı.

## Amaç
Vibecoding ile (Cursor, Claude Code, Xcode + AI) Swift uygulaması geliştirenlerin mimariyi, akışı, neyin nerede olduğunu ve AI değişikliklerinin nereye dokunduğunu görmesi. Projeye yeni katılanın hızlıca adapte olması.

## Kararlar
- Biçim: CLI + yerel web arayüzü (`archlens scan`, `archlens serve`)
- İlk dil: Swift (detaylı). Diğer diller sonradan "dil paketi" olarak eklenecek.
- Çalışma yeri: ~/Developer/ArchLens
- Test projesi: ~/deckOS (gerekirse ~/Developer içindekiler)

## Test projesi: deckOS (2026-12-15 tespiti)
- 245 Swift dosyası, ~60 bin satır (build/ ve .build/ hariç; ilk sayım .build/ içini de saymıştı); Apps/DeckHost (macOS, menü çubuğu), Apps/DeckRemote (iOS/iPadOS), Packages/DeckCore (SwiftPM, testli)
- Xcode projesi project.yml'den (XcodeGen) üretiliyor
- build/sim/Index.noindex mevcut → Index Store katmanı ilk günden denenebilir
- SwiftUI ağırlıklı, az miktarda UIKit/AppKit köprüsü
- Kökte .vibemap/ var (MAP.md, analysis.json, flows.json): dosya düzeyinde harita, Türkçe özetler, elle tanımlı akışlar. ArchLens bunun üstüne sembol düzeyinde graf ve AI diff etki analizi koymalı.

## Swift analiz motoru: katmanlı yaklaşım
| Katman | Ne verir | Gereken | Doğruluk |
|---|---|---|---|
| Xcode Index Store (IndexStoreDB) | Derleyicinin çözdüğü semboller, gerçek çağrı grafiği, protokol uygulamaları, override'lar | Projenin en az bir kez Xcode/SwiftPM ile derlenmiş olması (DerivedData) | En yüksek |
| SwiftSyntax | Tipler, fonksiyonlar, SwiftUI view ağacı, property wrapper'lar (@State, @Observable), extension'lar | Sadece kaynak kod | Yüksek (sözdizimsel; tip çözümü yok) |
| tree-sitter-swift | Hızlı kaba parse | Sadece kaynak kod | Orta |

**Öneri:** CLI'yi Swift ile yaz (SwiftPM). Önce Index Store, yoksa SwiftSyntax'e düş. tree-sitter'ı Swift için kullanma; ileride başka diller eklenirken ortak katman olarak gelir.
Benzer yaklaşım: grapha (Index Store → SwiftSyntax → tree-sitter sırası).

## Dil paketi mimarisi
- Çekirdek dilden bağımsız: ortak graf şeması (Node: modül/dosya/tip/fonksiyon/ekran; Edge: calls/references/conforms/navigates/owns-state), SQLite deposu, diff motoru, AI özet katmanı, web arayüzü
- Her dil bir "analyzer" uygular: kaynak → ortak graf JSON'u. Swift analyzer Swift ile yazılır; ileride TS/Python analyzer'ları tree-sitter ile ayrı süreç olarak eklenir (CLI aralarındaki köprü JSON)

## MVP özellikleri (Swift'e özel)
1. **Mimari haritası:** Modüller/target'lar, katmanlar (View, ViewModel, Service, Model), bağımlılıklar. Her kutuda AI özeti.
2. **SwiftUI ekran akışı:** NavigationStack/sheet/NavigationLink'ten ekranlar arası geçiş haritası, her ekranın view ağacı ve state kaynakları.
3. **Akış görünümü:** Bir buton aksiyonundan network/persistence katmanına kadar çağrı zinciri.
4. **AI değişiklik etki haritası:** git diff → değişen semboller → haritada renklendirme + dolaylı etkilenenler + sade dille özet.
5. **Onboarding turu:** "Projeyi 10 dakikada tanı" rehberi.

## Teknoloji
- Analiz CLI: Swift, swift-syntax, indexstore-db, swift-argument-parser
- Depolama: SQLite (graf), JSON export
- AI özetleri: Claude API, sadece gerekli kod parçaları gönderilir
- Web arayüzü: React + React Flow, CLI'nin gömülü yerel sunucusundan servis edilir
- Platform: macOS (Xcode projeleri için doğal hedef)

## İlk adımlar
1. SwiftPM paketi + `archlens scan <yol>`: SwiftSyntax ile sembol ve dosya grafiği JSON'u
2. Index Store entegrasyonu: gerçek çağrı ve referans kenarları
3. Web arayüzünde harita
4. git diff bindirme
5. SwiftUI ekran akışı, AI özetleri, onboarding turu

## Açık sorular
- ~~deckOS'taki .vibemap çıktısını hangi araç üretti?~~ Efe'nin eski denemesi, rafa kalktı.
- Hedef platformlar: deckOS'a göre iOS + macOS + SwiftPM birlikte destekleniyor (varsayım)

## Durum

### MVP özellikleri
| Özellik | Durum | Yapılan | Eksik |
|---|---|---|---|
| 1. Mimari haritası | Büyük ölçüde | Modüller, dosyalar, tipler, kim kimi kullanıyor (Files) | Katmanlar (View, Service, Model) ayrılmıyor; kutu başına AI özeti yok |
| 2. SwiftUI ekran akışı | Büyük ölçüde | Hangi ekran hangisini nasıl açıyor, state'ler (Screens) | View ağacı çizilmiyor; `TabView` sekmeleri ve yardımcı fonksiyonla açılan ekranlar bulunmuyor |
| 3. Akış görünümü | Tamam | Flows ve `archlens flow`: istenen düğme veya fonksiyondan ağ, dosya, anahtar zinciri, sistem ve state değişikliklerine kadar adımlar | Saklanan closure, bildirim, delegate, hesaplanan property ve `didSet` izlenmiyor; üçüncü taraf kütüphaneler işaretlenmiyor |
| 4. Değişiklik etki haritası | Tamam | `archlens diff`, Changes, istenince Claude'un açıklaması | Okunan property'ler izlenmiyor; silinen kodun eski kullanıcıları listelenmiyor |
| 5. Giriş turu | Tamam | Tour ve `archlens tour --out`, Türkçe ve İngilizce | Belge yorumları çevrilmiyor, kaynakta yazdığı dilde kalıyor |

### İlk plandan değişenler
- **SQLite yok:** dosyalar aynı anda okunuyor ve değişmeyenler program açıkken bellekte tutuluyor; diske saklamaya gerek olmadı.
- **React yok:** web arayüzü programın içine gömülü tek bir HTML dosyası.
- **AI, API anahtarıyla değil** Mac'teki `claude` komutuyla ve yalnızca istenince çalışıyor.

### Bilinen genel eksikler
- Derlenmemiş veya derlemeden sonra değişmiş dosyalarda bağlantılar isimle eşleşiyor, yanlış olabilir. “Keep links exact” anahtarı veya `serve --fresh-index` bunu projenin bir kopyasını derleyerek giderir.
- deckOS, HeadLink, mixr ve ArchLens'in kendisinde denendi. UIKit ağırlıklı, storyboard kullanan veya çok büyük bir projede denenmedi.
- Swift olmayan kod (HeadLink'teki C++ köprüsü gibi) haritada yok.
- Kurulum paketi yok; kaynaktan derleniyor.

### Önerilen yol haritası
1. ~~**Akış görünümü**~~ Tamam.
2. ~~**Başka projelerde deneme**~~ Tamam: HeadLink, mixr, ArchLens.
   - **Arayüz iyileştirmesi (Efe'nin onayını bekliyor, başlanmadı):** Türkçe/İngilizce seçeneği, sade ilk ekran, ortak tasarım, satırdan Xcode'a geçiş.
3. **Kolay kurulum:** tek komutla kurulan sürüm. GitHub'a koyma kararı buna bağlı.
4. **Daha doğru etki:** okunan property'leri ve silinen kodun eski kullanıcılarını izlemek.
5. **Katmanlar ve kutu özetleri:** özetler yine yalnızca istenince.
6. **İkinci dil paketi:** hangisi olacağı ihtiyaca göre.
