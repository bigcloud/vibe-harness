from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class Note:
    id: int
    title: str
    body: str = ""


def add_note(notes: list[Note], title: str, body: str = "") -> Note:
    """Add a note with a positive, monotonically increasing id."""
    title = title.strip()
    if not title:
        raise ValueError("title must not be empty")
    next_id = max((note.id for note in notes), default=0) + 1
    note = Note(id=next_id, title=title, body=body.strip())
    notes.append(note)
    return note


def list_notes(notes: list[Note]) -> list[Note]:
    """Return a snapshot of the notes in insertion order."""
    return list(notes)


def search_notes(notes: list[Note], query: str) -> list[Note]:
    """Find notes whose title or body contains query, ignoring case."""
    needle = query.strip().lower()
    if not needle:
        return list(notes)
    return [
        note
        for note in notes
        if needle in note.title.lower() or needle in note.body.lower()
    ]
