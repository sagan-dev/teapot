import Foundation
import Testing
@testable import TeapotCore

@Suite struct MarkupFormatterTests {
    @Test func dialectDetection() {
        #expect(MarkupFormatter.dialect(contentType: "text/html; charset=utf-8", body: "") == .html)
        #expect(MarkupFormatter.dialect(contentType: "application/soap+xml", body: "") == .xml)
        #expect(MarkupFormatter.dialect(contentType: "image/svg+xml", body: "") == .xml)
        #expect(MarkupFormatter.dialect(contentType: "application/json", body: "<html>") == nil)
        #expect(MarkupFormatter.dialect(contentType: nil, body: "  <!DOCTYPE html><html></html>") == .html)
        #expect(MarkupFormatter.dialect(contentType: "text/plain", body: "<?xml version=\"1.0\"?><a/>") == .xml)
    }

    @Test func htmlGolden() {
        let input = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>418 Teapot</title><style>p { color: red }
          b{}</style></head><body><h1 class="big">I'm a   teapot</h1><p>Short and <b>stout</b></p><br><ul><li>Spout<li>Handle</ul><pre>  keep
           this</pre><!-- note --><script>if (a < b) { go() }</script></body></html>
        """
        let expected = """
        <!DOCTYPE html>
        <html>
          <head>
            <meta charset="utf-8">
            <title>418 Teapot</title>
            <style>p { color: red }
          b{}</style>
          </head>
          <body>
            <h1 class="big">I'm a teapot</h1>
            <p>
              Short and
              <b>stout</b>
            </p>
            <br>
            <ul>
              <li>
                Spout
                <li>
                  Handle
            </ul>
            <pre>  keep
           this</pre>
            <!-- note -->
            <script>if (a < b) { go() }</script>
          </body>
        </html>

        """
        #expect(MarkupFormatter.format(input) == expected)
    }

    @Test func xmlGolden() {
        let input = #"<?xml version="1.0"?><soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/"><soap:Body><Brew temp="95"/><Note><![CDATA[<raw>]]></Note></soap:Body></soap:Envelope>"#
        let expected = """
        <?xml version="1.0"?>
        <soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
          <soap:Body>
            <Brew temp="95"/>
            <Note>
              <![CDATA[<raw>]]>
            </Note>
          </soap:Body>
        </soap:Envelope>

        """
        #expect(MarkupFormatter.format(input, dialect: .xml) == expected)
    }

    @Test func toleratesBrokenMarkup() {
        #expect(MarkupFormatter.format("just text") == nil)
        let out = MarkupFormatter.format("<div><span>a</div></p><img src='x>y'")
        #expect(out == "<div>\n  <span>\n    a\n</div>\n</p>\n<img src='x>y'\n")
        #expect(MarkupFormatter.format("<a title=\"x > y\">t</a>") == "<a title=\"x > y\">t</a>\n")
    }

    @Test func highlighting() {
        let text = #"<a href="/x">Tea &amp; cake</a><!-- c -->"#
        let kinds = MarkupFormatter.highlight(text).map { ($0.kind, (text as NSString).substring(with: $0.range)) }
        #expect(kinds.map(\.0) == [.markupPunctuation, .markupTag, .markupAttribute, .markupPunctuation, .markupValue, .markupPunctuation,
                                   .markupEntity, .markupPunctuation, .markupTag, .markupPunctuation, .markupComment])
        #expect(kinds[4].1 == "\"/x\"")
        #expect(kinds[6].1 == "&amp;")
    }

    @Test func formRows() {
        let rows = FormURLEncoded.rows("leaf=earl+grey&temp=95%C2%B0&empty=&flag")
        #expect(rows.map(\.name) == ["leaf", "temp", "empty", "flag"])
        #expect(rows.map(\.value) == ["earl grey", "95°", "", ""])
    }
}
