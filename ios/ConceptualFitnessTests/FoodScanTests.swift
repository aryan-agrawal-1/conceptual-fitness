import UIKit
import XCTest
@testable import ConceptualFitness

/// A printed table, with each piece of text at its distance from the left.
private typealias Table = [[(text: String, x: CGFloat)]]

private let ukTable: Table = [
    [("Typical values", 0), ("Per 100g", 300), ("Per 2 biscuits (37.5g)", 480)],
    [("Energy", 0), ("1531kJ", 300), ("574kJ", 480)],
    [("362kcal", 300), ("136kcal", 480), ("7%", 800)],
    [("Fat", 0), ("2.0g", 300), ("0.8g", 480), ("1%", 800)],
    [("of which saturates", 0), ("0.6g", 300), ("0.2g", 480)],
    [("Carbohydrate", 0), ("69g", 300), ("26g", 480)],
    [("of which sugars", 0), ("4.2g", 300), ("1.6g", 480)],
    [("Fibre", 0), ("10g", 300), ("3.8g", 480)],
    [("Protein", 0), ("12g", 300), ("4.5g", 480)],
    [("Salt", 0), ("0.28g", 300), ("0.10g", 480)]
]
private let ukAmounts: [Nutrient: Double] = [
    .calories: 362, .fat: 2, .carbs: 69, .sugar: 4.2, .fiber: 10, .protein: 12, .sodium: 112
]

final class NutritionLabelTests: XCTestCase {
    private func label(_ table: Table, slope: CGFloat = 0) -> NutritionLabel? {
        NutritionLabel(table.enumerated().flatMap { row, cells in
            cells.flatMap { cell in
                var x = cell.x
                return cell.text.split(separator: " ").map { word in
                    let width = CGFloat(word.count) * 10
                    defer { x += width + 10 }
                    return LabelWord(text: String(word), box: CGRect(x: x, y: CGFloat(row) * 30 + x * slope, width: width, height: 20))
                }
            }
        })
    }

    func testTheColumnForAHundredGramsIsUsed() throws {
        for slope in [0, 0.02, -0.02] {
            let read = try XCTUnwrap(label(ukTable, slope: slope))
            XCTAssertEqual(read.amounts, ukAmounts, "slope \(slope)")
            XCTAssertEqual(read.weight, 100)
            XCTAssertEqual(read.serving, 37.5)
            XCTAssertTrue(read.listsSalt)
        }
    }

    func testUnitsInTheFirstColumnAndAServingThatComesFirst() throws {
        let read = try XCTUnwrap(label([
            [("Per 30g serving", 300), ("Per 100g", 500)],
            [("Energy (kJ/kcal)", 0), ("450/107", 300), ("1500/358", 500)],
            [("Fat (g)", 0), ("1", 300), ("3,3", 500)],
            [("Salt (g)", 0), ("0.1", 300), ("0.33", 500)]
        ]))
        XCTAssertEqual(read.amounts, [.calories: 358, .fat: 3.3, .sodium: 132])
        XCTAssertEqual(read.serving, 30)
    }

    func testAUSLabelIsForItsServing() throws {
        let read = try XCTUnwrap(label([
            [("Serving size 2/3 cup (55g)", 0)], [("Calories", 0), ("230", 300)], [("Total Fat 8g", 0), ("10%", 300)],
            [("Saturated Fat 1g", 0), ("5%", 300)], [("Sodium 160mg", 0), ("7%", 300)], [("Total Carbohydrate 37g", 0), ("13%", 300)],
            [("Includes 10g Added Sugars", 0), ("20%", 300)], [("Protein 3g", 0)]
        ]))
        XCTAssertEqual(read.amounts, [.calories: 230, .fat: 8, .sodium: 160, .carbs: 37, .protein: 3])
        XCTAssertEqual(read.weight, 55)
        XCTAssertFalse(read.listsSalt)
    }

    func testAmountsInASentence() throws {
        let read = try XCTUnwrap(label([
            [("Nutrition per 100ml: Energy 180kJ/42kcal, Fat 0g, of which saturates 0g,", 0)],
            [("Carbohydrate 10.6g, of which sugars 10.6g, Protein 0g, Salt 0g", 0)]
        ]))
        XCTAssertEqual(read.amounts, [.calories: 42, .fat: 0, .carbs: 10.6, .sugar: 10.6, .protein: 0, .sodium: 0])
        XCTAssertEqual(read.unit, "ml")
    }

    func testOnlyTheServingColumnInView() throws {
        let read = try XCTUnwrap(label([
            [("Per 100g", 300), ("Per crumpet (55g)", 480)], [("Energy", 0), ("99kcal", 480)],
            [("Fat", 0), ("0.4g", 480)], [("Carbohydrate", 0), ("19.6g", 480)], [("Protein", 0), ("3.3g", 480)]
        ]))
        XCTAssertEqual(read.weight, 55)
        XCTAssertEqual(read.amounts, [.calories: 99, .fat: 0.4, .carbs: 19.6, .protein: 3.3])
    }

    func testTheAmountsSayWhichColumnIsWhichWhenTheHeaderIsBent() throws {
        let read = try XCTUnwrap(label([
            [("Per 100g", 520), ("Per crumpet (55g)", 600)], [("Energy", 0), ("180kcal", 300), ("99kcal", 480)],
            [("Carbohydrate", 0), ("35.6g", 300), ("19.6g", 480)], [("Protein", 0), ("6.0g", 300), ("3.3g", 480)]
        ]))
        XCTAssertEqual(read.weight, 100)
        XCTAssertEqual(read.amounts, [.calories: 180, .carbs: 35.6, .protein: 6])
    }

    func testTheServingColumnBesideADailyAmountWhenGlareHidesTheFirst() throws {
        let read = try XCTUnwrap(label([
            [("Per 100g", 300), ("Per crumpet (55g)", 480), ("Reference intake", 660)],
            [("Energy", 0), ("97kcal", 490), ("2000kcal", 670)], [("Fat", 0), ("0.4g", 490), ("70g", 670)],
            [("Carbohydrate", 0), ("19.4g", 490), ("260g", 670)], [("Protein", 0), ("3.3g", 490), ("50g", 670)]
        ]))
        XCTAssertEqual(read.weight, 55)
        XCTAssertEqual(read.amounts, [.calories: 97, .fat: 0.4, .carbs: 19.4, .protein: 3.3])
    }

    func testTwoColumnsAreToldApartWithoutTheFirstHeader() throws {
        let read = try XCTUnwrap(label([
            [("Per crumpet (55g)", 480), ("Reference intake", 660)],
            [("Energy", 0), ("176kcal", 300), ("97kcal", 480), ("2000kcal", 660)], [("Fat", 0), ("0.8g", 300), ("0.4g", 480), ("70g", 660)],
            [("Carbohydrate", 0), ("35.3g", 300), ("19.4g", 480), ("260g", 660)], [("Protein", 0), ("6.0g", 300), ("3.3g", 480), ("50g", 660)]
        ]))
        XCTAssertEqual(read.weight, 100)
        XCTAssertEqual(read.amounts, [.calories: 176, .fat: 0.8, .carbs: 35.3, .protein: 6])
    }

    func testTheHeaderOfAVitaminTableIsNotForTheAmountsAboveIt() throws {
        let read = try XCTUnwrap(label([
            [("Per slice (10.5g)", 480)], [("Energy", 0), ("37kcal", 480)], [("Carbohydrate", 0), ("7.1g", 480)],
            [("Protein", 0), ("1.1g", 480)], [("Typical values", 0), ("Per 100g", 660)], [("Iron", 0), ("20%", 660)]
        ]))
        XCTAssertEqual(read.weight, 10.5)
        XCTAssertEqual(read.amounts, [.calories: 37, .carbs: 7.1, .protein: 1.1])
    }

    func testTheWeightIsLeftOutWhenTheColumnCannotBeTold() throws {
        let farFromItsHeader = try XCTUnwrap(label([
            [("Per 100g", 300)], [("Energy", 0), ("97kcal", 520)], [("Carbohydrate", 0), ("19.4g", 520)], [("Protein", 0), ("3.3g", 520)]
        ]))
        XCTAssertNil(farFromItsHeader.weight)
        let unexplained = try XCTUnwrap(label([
            [("Per pack (30g)", 480)], [("Energy", 0), ("176kcal", 300), ("97kcal", 480)],
            [("Carbohydrate", 0), ("35.3g", 300), ("19.4g", 480)], [("Protein", 0), ("6.0g", 300), ("3.3g", 480)]
        ]))
        XCTAssertNil(unexplained.weight)
    }

    func testAnEmptyPictureIsNotALabel() {
        XCTAssertNil(NutritionLabel([]))
    }

    func testMisreadUnitsArePutRight() throws {
        let read = try XCTUnwrap(label([
            [("per 1009", 300)], [("Energy", 0), ("362kcal", 300)], [("Fat", 0), ("4.29", 300)], [("Protein", 0), ("O.5g", 300)]
        ]))
        XCTAssertEqual(read.amounts, [.calories: 362, .fat: 4.2, .protein: 0.5])
        XCTAssertEqual(read.weight, 100)
    }

    private func changing(_ row: Int, to cells: [(text: String, x: CGFloat)]) -> Table {
        var table = ukTable
        table[row] = cells
        return table
    }

    func testAClaimAboveTheTableIsNotItsHeader() throws {
        let claims: Table = [[("A source of protein - 22.8g per 100g", 400)], [("Net weight 450g", 0)]]
        let read = try XCTUnwrap(label(claims + ukTable))
        XCTAssertEqual(read.amounts, ukAmounts)
        XCTAssertEqual(read.serving, 37.5)
    }

    func testThePacketWeightIsNotAServing() throws {
        let read = try XCTUnwrap(label([[("450g", 0)], [("Energy", 0), ("362kcal", 300)], [("Fat", 0), ("2.0g", 300)]]))
        XCTAssertNil(read.serving)
        XCTAssertNil(read.weight)
    }

    func testAnAmountThatLostItsDecimalPointIsLeftOut() throws {
        let sugars = try XCTUnwrap(label(changing(6, to: [("of which sugars", 0), ("42g", 300), ("1.6g", 480)])))
        XCTAssertNil(sugars.amounts[.sugar])
        XCTAssertEqual(sugars.amounts.count, ukAmounts.count - 1)
        let oneColumn = try XCTUnwrap(label([
            [("Per 100g", 300)], [("Energy", 0), ("394kcal", 300)], [("Fat", 0), ("2.7g", 300)],
            [("Carbohydrate", 0), ("82.3g", 300)], [("Protein", 0), ("85g", 300)]
        ]))
        XCTAssertEqual(oneColumn.amounts, [.calories: 394, .fat: 2.7, .carbs: 82.3])
    }

    func testAnAmountFromTheServingColumnIsLeftOut() throws {
        let read = try XCTUnwrap(label(changing(8, to: [("Protein", 0), ("4.5g", 480)])))
        XCTAssertNil(read.amounts[.protein])
        XCTAssertEqual(read.amounts[.carbs], 69)
    }

    func testEnergySetApartFromTheOtherAmounts() throws {
        var table = changing(1, to: [("Energy", 0), ("1,531kJ", 130), ("362kcal", 230), ("574kJ", 360), ("136kcal", 480)])
        table.remove(at: 2)
        XCTAssertEqual(try XCTUnwrap(label(table)).amounts, ukAmounts)
    }

    func testWhatAnAdultNeedsInADayIsNotInTheFood() throws {
        var table = changing(1, to: [("Energy", 0), ("1531kJ", 300), ("574kJ", 480), ("8400kJ", 800)])
        table.insert([("2000kcal", 800)], at: 2)
        XCTAssertEqual(try XCTUnwrap(label(table)).amounts, ukAmounts)
        let withoutEnergy = [ukTable[0]] + ukTable[3...] + [[("Reference intake of an average adult (8400kJ/2000kcal)", 0)]]
        XCTAssertNil(try XCTUnwrap(label(withoutEnergy)).amounts[.calories])
    }

    func testCaloriesThatDisagreeWithTheKilojoulesAreLeftOut() throws {
        XCTAssertNil(try XCTUnwrap(label(changing(2, to: [("862kcal", 300), ("136kcal", 480)]))).amounts[.calories])
    }

    func testTooFewCaloriesAreNoticedWhenSomeAmountsAreMissing() {
        XCTAssertTrue(NutritionLabel.looksWrong([.calories: 39, .sugar: 80.8], weight: 100))
        XCTAssertFalse(NutritionLabel.looksWrong([.calories: 362, .sugar: 4.2], weight: 100))
    }

    func testOtherTextIsNotALabel() {
        XCTAssertNil(label([[("Ingredients: Wheat (95%), Sugar, Salt, Protein", 0)], [("Best before 12 2027", 0)]]))
        XCTAssertNil(label([]))
    }

    func testAmountsThatDoNotAddUpAreNoticed() {
        XCTAssertFalse(NutritionLabel.looksWrong(ukAmounts, weight: 100))
        var misread = ukAmounts
        misread[.carbs] = 6.9
        XCTAssertTrue(NutritionLabel.looksWrong(misread, weight: 100))
        misread[.fat] = nil
        XCTAssertFalse(NutritionLabel.looksWrong(misread, weight: 100))
    }

    private func picture(bend: CGFloat = 0) -> UIImage {
        let size = CGSize(width: 1000, height: 660)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for (row, cells) in ukTable.enumerated() {
                for cell in cells {
                    let x = 40 + cell.x
                    context.cgContext.saveGState()
                    context.cgContext.translateBy(x: x, y: 30 + CGFloat(row) * 50 + bend * x * x / 2000)
                    context.cgContext.rotate(by: atan(bend * x / 1000))
                    (cell.text as NSString).draw(
                        at: .zero, withAttributes: [.font: UIFont.systemFont(ofSize: 26), .foregroundColor: UIColor.black]
                    )
                    context.cgContext.restoreGState()
                }
            }
        }
    }

    func testAPrintedTableIsReadFromAPicture() async throws {
        let read = try await LabelReader.read(picture())
        XCTAssertEqual(read?.amounts, ukAmounts)
        XCTAssertEqual(read?.serving, 37.5)
    }

    func testATableOnACurvedPacketIsReadFromAPicture() async throws {
        let read = try await LabelReader.read(picture(bend: 0.2))
        XCTAssertEqual(read?.amounts, ukAmounts)
    }

    func testACorrectedLabelBecomesAFood() throws {
        var draft = LabelDraft(try XCTUnwrap(label(ukTable)), name: "")
        XCTAssertEqual(draft.title(.sodium), "Salt")
        XCTAssertEqual(draft.amounts[.sodium], "0.28")
        XCTAssertNotNil(draft.problem)
        XCTAssertNil(draft.food)
        draft.name = " Wheat biscuits "
        draft.amounts[.sodium] = "0.5"
        draft.amounts[.fiber] = ""
        let food = try XCTUnwrap(draft.food)
        XCTAssertEqual(food.name, "Wheat biscuits")
        XCTAssertEqual(food.per100[.sodium], 200)
        XCTAssertNil(food.per100[.fiber])
        XCTAssertEqual(food.portions, [FoundFood.Portion(name: "1 serving", grams: 37.5)])
        XCTAssertEqual(food.value(grams: 37.5).origin, "label")
        draft.amounts[.fat] = "lots"
        XCTAssertNil(draft.food)
    }

    func testAmountsForAServingAreScaled() throws {
        var draft = LabelDraft(try XCTUnwrap(label([
            [("Serving size 55g", 0)], [("Calories", 0), ("220", 300)], [("Total Fat 11g", 0)]
        ])), name: "Granola")
        XCTAssertEqual(try XCTUnwrap(draft.food?.per100[.calories]), 400, accuracy: 0.001)
        draft.weight = "50"
        XCTAssertEqual(try XCTUnwrap(draft.food?.per100[.calories]), 440, accuracy: 0.001)
        XCTAssertEqual(draft.food?.portions.first?.grams, 50)
        draft.weight = ""
        XCTAssertNil(draft.food)
    }
}

@MainActor
final class FoodScanTests: XCTestCase {
    private let oats = FoundFood(id: .openFoodFacts(barcode: "5010029000023"), name: "Oats", per100: [.calories: 370])

    /// Waits for the work that a scan starts.
    private func settle(_ scan: FoodScan) async {
        for _ in 0..<200 where scan.phase == .lookingUp || scan.phase == .reading { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func catalogue(_ reply: @escaping @MainActor () throws -> String) -> FoodCatalogue {
        let load: @MainActor (URLRequest) async throws -> Data = { _ in Data(try reply().utf8) }
        let connection = InsightsConnection(authStore: .signedOut, cache: nil, currentUserID: { "test" }, perform: load)
        return FoodCatalogue(connection: connection, loadPublic: load)
    }

    func testAScannedProductKeepsItsOriginAndEnglishName() async throws {
        let food = try await catalogue { """
        {"status": 1, "product": {"code": "5010029000023", "product_name": "Volkoren", "product_name_en": "Wholegrain",
         "brands": "Weetabix", "nutriments": {"energy-kcal_100g": 362}}}
        """ }.product(barcode: "5010029000023")
        XCTAssertEqual(food?.loggedName, "Wholegrain, Weetabix")
        XCTAssertEqual(food?.value(grams: 50).origin, "barcode")
    }

    func testAnUnlistedBarcodeIsNotAFailure() async throws {
        let missing = try await catalogue { throw HTTPResponseError(statusCode: 404, code: nil) }.product(barcode: "50000000")
        XCTAssertNil(missing)
        let empty = try await catalogue { #"{"status": 0, "code": "50000000"}"# }.product(barcode: "50000000")
        XCTAssertNil(empty)
        do {
            _ = try await catalogue { throw HTTPResponseError(statusCode: 500, code: nil) }.product(barcode: "50000000")
            XCTFail("A failed lookup must not look like a missing product")
        } catch {
            XCTAssertEqual(InsightsConnection.status(error), 500)
        }
    }

    func testAFoundProductOpens() async {
        let scan = FoodScan { [oats] _ in oats }
        let opened = expectation(description: "opened")
        scan.lookUp("5010029000023") { food in
            XCTAssertEqual(food.name, "Oats")
            opened.fulfill()
        }
        await fulfillment(of: [opened], timeout: 2)
        scan.pause()
        XCTAssertEqual(scan.phase, .found(oats), "It can be opened again after going back")
    }

    func testAProductWithoutAmountsOffersItsLabelByName() async {
        let scan = FoodScan { _ in FoundFood(id: .openFoodFacts(barcode: "1"), name: "Marmite", per100: [:]) }
        scan.lookUp("50184453") { _ in XCTFail("Nothing to log yet") }
        await settle(scan)
        XCTAssertEqual(scan.phase, .missing(name: "Marmite"))
        XCTAssertEqual(scan.name, "Marmite")
    }

    func testAFailedLookupCanBeRetried() async {
        var codes: [String] = []
        let scan = FoodScan { code in
            codes.append(code)
            if codes.count == 1 { throw URLError(.notConnectedToInternet) }
            return nil
        }
        scan.lookUp("5 010029 000023") { _ in }
        await settle(scan)
        guard case .failed(let message) = scan.phase else { return XCTFail("Should have failed") }
        XCTAssertTrue(message.contains("offline"))
        scan.retry { _ in }
        await settle(scan)
        XCTAssertEqual(scan.phase, .missing(name: nil))
        XCTAssertEqual(codes, ["5010029000023", "5010029000023"])
    }

    func testABarcodeNextToTheLabelIsLookedUpOnce() async {
        var codes: [String] = []
        let scan = FoodScan { code in
            codes.append(code)
            return nil
        }
        let table = ["Typical values per 100g", "Energy", "1531kJ / 362kcal", "Protein 12g"]
        for _ in 0..<3 {
            scan.see(barcodes: ["5010029000023"], texts: table) { _ in }
            await settle(scan)
        }
        XCTAssertEqual(codes, ["5010029000023"])
        XCTAssertEqual(scan.phase, .missing(name: nil))
        XCTAssertTrue(scan.seesLabel)
        scan.see(barcodes: ["5010029000023", "5000157024671"], texts: []) { _ in }
        await settle(scan)
        XCTAssertEqual(codes, ["5010029000023", "5000157024671"])
        XCTAssertTrue(scan.seesLabel)
    }

    func testABarcodeDoesNotInterruptReadingALabel() async {
        let scan = FoodScan(product: { _ in
            XCTFail("The label comes first")
            return nil
        }, read: { _ in nil })
        scan.readLabel(from: { UIImage() }, check: { _ in })
        scan.see(barcodes: ["5010029000023"], texts: []) { _ in }
        XCTAssertEqual(scan.phase, .reading)
        await settle(scan)
    }

    func testLeavingDuringALookupAllowsTheBarcodeAgain() async {
        var codes: [String] = []
        let scan = FoodScan { code in
            codes.append(code)
            return nil
        }
        scan.see(barcodes: ["5010029000023"], texts: []) { _ in }
        scan.pause()
        XCTAssertEqual(scan.phase, .looking)
        codes = []
        scan.see(barcodes: ["5010029000023"], texts: []) { _ in }
        await settle(scan)
        XCTAssertEqual(scan.phase, .missing(name: nil))
        XCTAssertEqual(codes.last, "5010029000023")
    }

    func testOnlyNutritionTablesCountAsLabels() {
        XCTAssertTrue(FoodScan.isLabel(["Energy", "Fat", "Carbohydrate"]))
        XCTAssertTrue(FoodScan.isLabel(["Calories 230", "Protein 3g"]))
        XCTAssertFalse(FoodScan.isLabel(["Ingredients: wheat, milk protein, sugar, salt"]))
        XCTAssertFalse(FoodScan.isLabel(["Energy 574kJ 136kcal", "Fat", "Saturates", "Sugars", "Salt"]))
        XCTAssertFalse(FoodScan.isLabel([]))
    }

    func testOnlyWholeBarcodesAreLookedUp() {
        XCTAssertEqual(FoodScan.barcode("5010 0290 0002 3"), "5010029000023")
        for bad in ["", "1234567", "123456789012345", "abcdefgh"] { XCTAssertNil(FoodScan.barcode(bad), bad) }
    }

    func testALabelThatCannotBeReadSaysSo() async {
        let scan = FoodScan(product: { _ in nil }, read: { _ in nil })
        scan.readLabel(from: { UIImage() }, check: { _ in XCTFail("Nothing was read") })
        await settle(scan)
        XCTAssertEqual(scan.phase, .unreadable)
        scan.readLabel(from: { throw URLError(.unknown) }, check: { _ in XCTFail("No picture was taken") })
        await settle(scan)
        XCTAssertEqual(scan.phase, .unreadable)
    }
}
