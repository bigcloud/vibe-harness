import unittest

from notes import add_note, list_notes, search_notes


class NotesTest(unittest.TestCase):
    def test_add_note_assigns_next_id(self):
        notes = []
        first = add_note(notes, "买牛奶", "周五前")
        second = add_note(notes, "写周报")
        self.assertEqual(first.id, 1)
        self.assertEqual(second.id, 2)
        self.assertEqual(second.body, "")

    def test_list_notes_returns_a_copy(self):
        notes = []
        add_note(notes, "买牛奶")
        snapshot = list_notes(notes)
        snapshot.clear()
        self.assertEqual(len(notes), 1)

    def test_blank_title_is_rejected(self):
        with self.assertRaises(ValueError):
            add_note([], "   ")


class SearchNotesTest(unittest.TestCase):
    def setUp(self):
        self.notes = []
        add_note(self.notes, "Buy MILK", "Friday before noon")
        add_note(self.notes, "写周报", "包含项目 Alpha 的进展")

    def test_search_title_is_case_insensitive(self):
        self.assertEqual(search_notes(self.notes, "buy milk"), [self.notes[0]])

    def test_search_body(self):
        self.assertEqual(search_notes(self.notes, "alpha"), [self.notes[1]])

    def test_search_matches_title_or_body(self):
        before = list(self.notes)
        hits = search_notes(self.notes, "FRIDAY")
        self.assertEqual(hits, [self.notes[0]])
        self.assertEqual(self.notes, before)

    def test_empty_query_returns_all_notes(self):
        result = search_notes(self.notes, "   ")
        self.assertEqual(result, self.notes)
        self.assertIsNot(result, self.notes)

    def test_no_match_returns_empty_list(self):
        self.assertEqual(search_notes(self.notes, "not-present"), [])
