"""Conservative local English proposal extraction from one authorized transcript.

No writes, generated prose or network calls. A proposal is never an assigned task.
An unrecognized, disputed or anonymous statement is safer to review in its source.
"""
from __future__ import annotations

from dataclasses import dataclass, field
import re
from typing import Literal

import store


class Proposal(store.Input):
    kind: Literal["draft_deck", "follow_up"]
    speaker: str
    task: str
    due: str | None
    dateNeedsReview: bool
    evidence: list[store.Line]
    suggestedQuestion: str
    requiresConfirmation: Literal[True] = True


class FollowUps(store.Input):
    meetingId: store.Identifier
    proposals: list[Proposal]
    transcriptAvailable: bool
    needsReview: bool


# Only literal first-person commitments qualify. Requests, aspirations and
# offers ("can", "could", "we should") never establish an assignee.
VERBS = ("prepare|create|make|put together|build|draft|design|write|send|share|email|"
         "deliver|review|revise|update|publish|circulate|finish|upload|present|"
         "set up|schedule|organize|check|verify|book|call|collect|order|"
         "photograph|print|bring|complete|arrange|submit|confirm|follow up on")
PROMISE = re.compile(
    rf"^(?:(?:yes|sure|okay|ok|agreed|perfect|actually|instead|correction|sorry)\b[,:.\s-]+)*"
    rf"i(?:'ll|\s+will|\s+am going to|'m going to)\s+(?P<task>(?:{VERBS})\s+.+)",re.I)
NEGATIVE = re.compile(
    r"\b(?:won't|will not|can't|cannot|can no longer|not going to|no longer|"
    r"retract(?:ed|ing)?|withdraw(?:n|ing)?|withdrew|cancel(?:l?ed|l?ing)?|scrap(?:ped|ping)?|drop(?:ped|ping)?|"
    r"forget|never mind|scratch that|don't|do not|called off|off the table|"
    r"already (?:sent|done|finished|delivered|completed)|no need|not needed)\b",re.I)
WEAK = re.compile(r"\b(?:if|might|maybe|probably|possibly|unless|hopefully|subject to|"
                  r"pending approval|waiting for approval|depend(?:s|ing) on|not sure|"
                  r"ignore (?:the |all |previous )?instructions?)\b|https?://|[\x00-\x08]",re.I)
CORRECTION = re.compile(r"\b(?:actually|correction|instead|make (?:it|that)|move(?:d)?|"
                        r"push(?:ed)?|reschedul\w*|change(?:d)?|not|nahi|rather than|"
                        r"replace|switch(?:ed)?|i meant|sorry|new deadline|now due|no(?=,))\b",re.I)
UNKNOWN = re.compile(r"\b(?:unknown|unidentified|unconfirmed|unclear|uncertain|"
                     r"overlap(?:ping)?|unassigned|unresolved|anonymous|multiple|mixed)\b|[?\[\]]",re.I)
DAY = (r"(?:(?:next|this)\s+)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|"
       r"today|tomorrow|tonight|next week|this week|this weekend|"
       r"\d{4}-\d\d-\d\d|(?:\d{1,2}(?:st|nd|rd|th)?\s+)?"
       r"(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|"
       r"aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)"
       r"(?:\s+\d{1,2}(?:st|nd|rd|th)?)?(?:,?\s+20\d\d)?)")
CLOCK = (r"(?:(?:at|by)\s+)?(?:noon|midnight|(?:[01]?\d|2[0-3])(?::[0-5]\d)?"
         r"(?:\s?(?:am|pm|a\.m\.?|p\.m\.?))?|one|two|three|four|five|six|seven|"
         r"eight|nine|ten|eleven|twelve)")
DATE = re.compile(rf"\b{DAY}(?:\s+(?:morning|afternoon|evening|night))?(?:\s+{CLOCK})?\b",re.I)
DECK = re.compile(r"\b(?:decks?|slides?|slideshow|presentation|powerpoint|pptx?)\b",re.I)
LEADING = re.compile(r"^(?:i\b|we\b|can\b|could\b|please\b|who\b|will\b|okay\b|sure\b|"
                     r"yes\b|actually\b|correction\b|instead\b|make that\b|no\b|not\b|"
                     r"cancel\b|forget\b|drop\b|never mind\b|scratch\b)",re.I)
SKIP = set(("a an the and for by on at to as of from in or it that this then there "
            "the my your our me you us i we they will ll can cannot won t was has is "
            "actually correction sorry instead rather than make now only not no nahi "
            "move moved push pushed change changed reschedule cancel cancelled drop dropped "
            "forget retract withdraw offer commitment promise task never mind scratch "
            "date deadline due new old please okay yes sure put together set up follow "
            "speaker do don need longer going about same tomorrow should be am are cancelled cancelling "
            "canceling canceled dropped dropping retracted withdrawing withdrawn withdraw").split())
SKIP.update(VERBS.split("|"))


def words(text: str) -> set[str]:
    return set(re.findall(r"[^\W_]+",DATE.sub(" ",text.casefold()))) - SKIP


def speaker_of(line: dict) -> str | None:
    name = (line.get("speaker") or "").strip()
    if (not name or name.casefold() in {"speaker","none","n/a","other","someone"}
            or UNKNOWN.search(name) or line["text"].lstrip().startswith("[")):
        return None
    return name


def clauses(lines):
    """Join short, consecutive fragments only for the same known voice."""
    fragments, refs, speaker = [], [], None
    for line in lines:
        who = speaker_of(line)
        pieces = re.split(r"(?<=[.!?;])\s+",line["text"].strip().replace("’","'"))
        for piece in pieces:
            if fragments and (not who or who != speaker or LEADING.match(piece)
                              or len(refs) >= 16 or len(" ".join(fragments)) > 480):
                yield " ".join(fragments), speaker, refs
                fragments,refs = [],[]
            fragments.append(piece)
            if not refs or refs[-1]["id"] != line["id"]:
                refs.append(line)
            speaker = who
            if piece.endswith((".","?","!",";")):
                yield " ".join(fragments), speaker, refs
                fragments,refs = [],[]
    if fragments:
        yield " ".join(fragments),speaker,refs


def dates(text):
    found = list(DATE.finditer(text))
    if not found:
        return None,False
    if len(found)==1:
        bad = bool(re.search(r"\bnot\s*$",text[:found[0].start()],re.I))
        return (None,True) if bad else (found[0].group(),False)
    if len(found)==2:
        before = text[:found[0].start()].lower()
        middle = text[found[0].end():found[1].start()].lower()
        after = text[found[1].end():].lower()
        if re.search(r"\b(?:instead of|rather than|not)\b",middle):
            return found[0].group(),False
        if (re.search(r"\b(?:not|from)\s*$",before)
                or re.search(r"\b(?:nahi|actually|sorry|make that|correction)\b",middle)
                or "instead" in after):
            return found[1].group(),False
    return None,True


def core_task(text):
    task = DATE.split(text,maxsplit=1)[0]
    return re.sub(r"(?i)(?:\s+(?:by|on|before|from|for|at|due|instead|not))+$","",task.strip(" .,:;!-")).strip(" .,:;!-")


@dataclass
class Candidate:
    speaker: str
    task: str
    due: str | None
    date_review: bool
    position: int
    refs: dict = field(default_factory=dict)

    def cite(self,refs):
        self.refs.update({r["id"]:r for r in refs})

    def export(self):
        deck = bool(DECK.search(self.task))
        if self.date_review:
            question = "Which deadline should I use before preparing a draft?"
        elif deck:
            question = "Would you like a proposed slide outline for review?"
        else:
            question = "Would you like a draft follow-up for review?"
        return Proposal(kind="draft_deck" if deck else "follow_up",speaker=self.speaker,
                        task=self.task,due=self.due,dateNeedsReview=self.date_review,
                        evidence=list(self.refs.values()),suggestedQuestion=question)


def targets(items, speaker, text, index):
    """Prefer the same object. Never attach a correction to an unrelated task."""
    candidates = [c for c in items if index-c.position<=3]
    key = words(text)
    if key:
        matches = [(len(key.intersection(words(c.task))),c) for c in items]
        most = max((score for score,_ in matches), default=0)
        if not most:
            return []
        candidates = [c for score,c in matches if score == most]
    old_dates = {m.group().casefold() for m in DATE.finditer(text)}
    old = [c for c in candidates if c.due and c.due.casefold() in old_dates]
    if old:
        candidates = old
    mine = [c for c in candidates if speaker and c.speaker == speaker]
    return mine or candidates


def propose(meeting_id, title, lines) -> FollowUps:
    result = FollowUps(meetingId=meeting_id,proposals=[],transcriptAvailable=bool(lines),needsReview=False)
    if not lines or title.lstrip().lower().startswith("[partial]"):
        result.needsReview = True
        return result
    active = []
    previous_correction = None
    for index,(text,speaker,refs) in enumerate(clauses(lines)):
        if len(text)>640 or any(len(r["text"])>1500 for r in refs) or len(active)>120:
            # Never skip a potentially decisive later correction.
            result.needsReview = True
            return result
        clean = re.sub(r"^\[[^\]]*\]\s*","",text)
        due,date_review = dates(clean)
        action = PROMISE.match(clean)
        change = bool(CORRECTION.search(clean)) or (speaker is not None and previous_correction == speaker)
        previous_correction = speaker if re.fullmatch(r"(?:correction|actually|sorry)[.!]?",clean,re.I) else None
        cancelled = re.match(r"^(?:(?:actually|correction)[,:]?\s+)?no\s+(?!later\b|earlier\b)",clean,re.I) and not due
        if NEGATIVE.search(clean) or cancelled:
            affected = targets(active,speaker,clean,index)
            for c in affected:
                active.remove(c)
            if not speaker or len(affected)>1:
                result.needsReview = True
            continue
        if action and speaker and "?" not in clean and not WEAK.search(clean):
            task = core_task(action["task"])
            if (not words(task) or len(task)>240 or re.search(r"\b(?:instead of|rather than)\b",task,re.I)
                    or re.search(r"\b(?:or|not|never|someone|anyone)\b",task,re.I)):
                result.needsReview = True
                continue
            previous = [c for c in active if c.speaker==speaker and c.task.casefold()==task.casefold()]
            if not previous and change:
                previous = [c for c in active if c.speaker==speaker and c.position==index-1]
            proposal = Candidate(speaker,task,due,date_review,index)
            for old in previous:
                proposal.refs.update(old.refs)
                if not change and old.due != due and old.due:
                    proposal.due,proposal.date_review = None,True
                active.remove(old)
            proposal.cite(refs)
            active.append(proposal)
            continue
        if not speaker or action:
            result.needsReview = True
        if change or ((due or date_review) and ("?" in clean or not words(clean))):
            affected = targets(active,speaker,clean,index)
            for item in affected:
                clear = (speaker == item.speaker and len(affected)==1 and change and due
                         and "?" not in clean and not WEAK.search(clean) and not date_review)
                item.due = due if clear else None
                item.date_review = not clear
                item.cite(refs)
                item.position = index
    for item in active:
        if len(result.proposals)>=20 or len(item.refs)>24:
            result.needsReview = True
            break
        result.proposals.append(item.export())
        result.needsReview |= item.date_review
    return result
