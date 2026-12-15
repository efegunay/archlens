# ArchLens — Plan (v0.1)

## Amaç
Vibecoding ile (Cursor, Claude Code, Xcode + AI) Swift uygulaması geliştirenlerin mimariyi, akışı, neyin nerede olduğunu ve AI değişikliklerinin nereye dokunduğunu görmesi. Projeye yeni katılanın hızlıca adapte olması.

## Kararlar
- Biçim: CLI + yerel web arayüzü (`archlens scan`, `archlens serve`)
- İlk dil: Swift (detaylı). Diğer diller sonradan "dil paketi" olarak eklenecek.
- Çalışma yeri: ~/Developer/ArchLens
- Test projesi: ~/deckOS (gerekirse ~/Developer içindekiler)

## Test projesi: deckOS (2026-12-15 tespiti)
- 492 Swift dosyası, ~108 bin satır (build/ hariç); Apps/DeckHost (macOS, menü çubuğu), Apps/DeckRemote (iOS/iPadOS), Packages/DeckCore (SwiftPM, testli)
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
- deckOS'taki .vibemap çıktısını hangi araç üretti? ArchLens onun devamı mı olacak?
- Hedef platformlar: deckOS'a göre iOS + macOS + SwiftPM birlikte destekleniyor (varsayım)
