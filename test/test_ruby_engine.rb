# frozen_string_literal: true

require "helper"

# What was found by comparing the engines with each other and with the specifications in
# verification/. Unless they say otherwise, these hold for the native engine too.
class TestRubyEngine < Nokogiri::TestCase
  def strict_errors(xml)
    Nokogiri::XML(xml, &:strict)
    []
  rescue Nokogiri::XML::SyntaxError => e
    [e.message]
  end

  def test_engine_is_known
    assert_includes(["native", "ruby"], Nokogiri::ENGINE)
    assert_equal(Nokogiri::ENGINE, Nokogiri::VERSION_INFO["nokogiri"]["engine"])
    assert_equal((ENV["NOKOGIRI_ENGINE"] == "ruby" && !Nokogiri.jruby?) ? "ruby" : "native", Nokogiri::ENGINE)
  end

  def test_end_tag_needs_a_name
    refute_empty(strict_errors("<a></>"))
    refute_empty(strict_errors("<a><b></></a>"))
  end

  def test_attributes_need_white_space_between_them
    refute_empty(strict_errors("<a b='1'c='2'/>"))
    refute_empty(strict_errors("<a xmlns:p=''b='1'/>"))
  end

  def test_nothing_may_follow_the_document_element
    skip("libxml2 overlooks this") unless Nokogiri::ENGINE == "ruby"

    # the undeclared prefix is an error, but not one that makes the document ill-formed
    refute_empty(strict_errors("<a p:b='1'/>]]>"))
  end

  def test_error_in_an_earlier_line_than_the_parser_has_reached
    skip("specific to how the Ruby engine counts lines") unless Nokogiri::ENGINE == "ruby"

    errors = Nokogiri::XML("<a><!--é\u000B -- \n\n --></a>").errors

    assert_equal([1], errors.map(&:line).uniq)
    assert(errors.all? { |e| e.column > 0 })
  end

  def test_undeclared_encoding_name_that_is_not_ascii
    assert_raises(Nokogiri::XML::SyntaxError) do
      Nokogiri::XML(%(<?xml version="1.0" encoding="Ué"?><a><名></a>), &:strict)
    end
  end

  def test_text_round_trip
    text = "\u00E9 &amp; <b> ]]> \"q\" 'a' \r\n\t \r \u{1D11E} \u0085"
    doc = Nokogiri::XML::Document.new
    root = doc.add_child(doc.create_element("a"))
    root["b"] = text
    root.add_child(Nokogiri::XML::Text.new(text, doc))

    [nil, "UTF-8", "US-ASCII", "ISO-8859-1", "UTF-16"].each do |encoding|
      copy = Nokogiri::XML(doc.to_xml(encoding: encoding), &:strict)

      assert_equal(text, copy.root.text, "text in #{encoding.inspect}")
      assert_equal(text, copy.root["b"], "attribute in #{encoding.inspect}")
    end
  end

  def test_references_and_text_form_one_node
    doc = Nokogiri::XML("<a>\n&lt;b&amp;lt;&gt;&quot;&apos;&#65;c</a>")

    assert_equal(1, doc.root.children.length)
    assert_equal("\n<b&lt;>\"'Ac", doc.root.text)
    assert_equal("<a>\n&lt;b&amp;lt;&gt;\"'Ac</a>", doc.root.to_xml)
  end

  def test_position_outside_of_predicates
    skip_unless_libxml2("this is up to the XPath implementation")
    doc = Nokogiri::XML("<a><b/><b/></a>")

    assert_raises(Nokogiri::XML::XPath::SyntaxError) { doc.xpath("position()") }
    assert_raises(Nokogiri::XML::XPath::SyntaxError) { doc.xpath("last()") }
    assert_equal(1, doc.xpath("//b[position() = last()]").length)
  end

  def test_duplicate_ids_in_html4
    skip_unless_libxml2_214
    doc = Nokogiri::HTML4("<p id='x'>1</p><a name='x'>2</a><p id='y'>3</p>")

    assert_equal(["ID x already defined"], doc.errors.map { |e| e.message[/ID.*/] })
  end

  def test_line_of_html4_text
    skip_unless_libxml2_214
    doc = Nokogiri::HTML4("<div>one\n\ntwo<p>\nthree</p></div>")

    assert_equal([1, 3], doc.xpath("//text()").map(&:line))
  end

  def test_reader_yields_what_precedes_an_error
    skip_unless_libxml2("Xerces reads ahead")
    seen = []

    assert_raises(Nokogiri::XML::SyntaxError) { Nokogiri::XML::Reader("<a>x&amp").each { |node| seen << node.name } }
    assert_equal(["a"], seen)
  end

  private

  def skip_unless_libxml2_214
    skip_unless_libxml2("specific to libxml2")
    skip("changed in libxml2 v2.14") unless Nokogiri.uses_libxml?(">= 2.14")
  end
end
