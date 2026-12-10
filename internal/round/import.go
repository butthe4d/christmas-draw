package round

import (
	"context"
	"errors"
	"strconv"
	"strings"

	"golang.org/x/text/unicode/norm"

	"github.com/butthe4d/christmas-draw/internal/locale"
	"github.com/butthe4d/christmas-draw/internal/store"
)

// ImportEntry is one line of a wish-list preset: a person and their items.
type ImportEntry struct {
	Line    int
	Name    string
	Items   []ItemInput
	OwnIdea bool // the line says the giver's own idea is welcome
}

// ImportCount is how many items an import gives (or would give) a person.
type ImportCount struct {
	Name    string
	Items   int
	OwnIdea bool
}

// ImportResult lists, in file order, who gets items and who is skipped
// because their list is not empty.
type ImportResult struct {
	Added   []ImportCount
	Skipped []string
}

// ownIdeaPhrases mark "the giver's own idea is welcome" rather than a thing
// to buy (compared NFC, lower-case, single-spaced).
var ownIdeaPhrases = map[string]bool{
	"pomysł własny": true,
	"własny pomysł": true,
	"own idea":      true,
}

func isOwnIdea(s string) bool {
	s = strings.ToLower(norm.NFC.String(strings.Join(strings.Fields(s), " ")))
	return ownIdeaPhrases[s]
}

// ParseWishes reads a preset: one line per person, "Name: wish, wish, ...".
// Blank lines and lines starting with # are ignored. An own-idea phrase is
// not an item: it sets OwnIdea, shown after the person's list.
func ParseWishes(text string) ([]ImportEntry, []locale.Msg) {
	var entries []ImportEntry
	var probs []locale.Msg
	seen := map[string]bool{}
	for i, raw := range strings.Split(text, "\n") {
		line := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		n := strconv.Itoa(i + 1)
		name, rest, ok := strings.Cut(line, ":")
		name = strings.TrimSpace(name)
		if !ok || name == "" {
			probs = append(probs, locale.M("import.line_format", "line", n))
			continue
		}
		var items []ItemInput
		ownIdea := false
		for _, w := range strings.Split(rest, ",") {
			w = strings.TrimSpace(w)
			switch {
			case w == "":
			case isOwnIdea(w):
				ownIdea = true
			default:
				items = append(items, ItemInput{Title: w})
			}
		}
		if len(items) == 0 && !ownIdea {
			probs = append(probs, locale.M("import.line_no_wishes", "line", n))
			continue
		}
		if seen[name] {
			probs = append(probs, locale.M("import.duplicate_name", "line", n, "name", name))
			continue
		}
		seen[name] = true
		entries = append(entries, ImportEntry{Line: i + 1, Name: name, Items: items, OwnIdea: ownIdea})
	}
	if len(entries) == 0 && len(probs) == 0 {
		probs = append(probs, locale.M("import.empty"))
	}
	return entries, probs
}

// ImportWishes gives each entry's person the entry's items (and own-idea
// mark), skipping people whose list is not empty (items or the mark). Names must match the people in the database.
// Nothing is written when there are problems or when apply is false (a
// preview); otherwise all items are added in one transaction. Lists must be
// editable (ErrNotEditable otherwise), as on the person page. Not affected by
// dry_run: wish lists are not messages.
func (r *Round) ImportWishes(ctx context.Context, entries []ImportEntry, apply bool) (ImportResult, []locale.Msg, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	var res ImportResult
	state, err := r.state(ctx, r.st)
	if err != nil {
		return res, nil, err
	}
	if !r.editable(state) {
		return res, nil, ErrNotEditable
	}
	people, err := r.st.People(ctx)
	if err != nil {
		return res, nil, err
	}
	byName := map[string]store.Person{}
	for _, p := range people {
		byName[p.Name] = p
	}
	counts, err := r.st.ItemCounts(ctx)
	if err != nil {
		return res, nil, err
	}
	lang := r.cfg.Language
	type add struct {
		person  store.Person
		items   []ItemInput
		ownIdea bool
	}
	var adds []add
	var probs []locale.Msg
	for _, e := range entries {
		n := strconv.Itoa(e.Line)
		p, ok := byName[e.Name]
		if !ok {
			probs = append(probs, locale.M("import.unknown_name", "line", n, "name", e.Name))
			continue
		}
		valid := make([]ItemInput, 0, len(e.Items))
		bad := false
		for _, in := range e.Items {
			v, err := validateItem(in)
			var ie *ItemError
			if errors.As(err, &ie) {
				probs = append(probs, locale.M("import.item_invalid", "line", n, "name", e.Name,
					"problem", locale.T(lang, ie.Key, nil)))
				bad = true
				break
			}
			valid = append(valid, v)
		}
		if bad {
			continue
		}
		if counts[p.ID] > 0 || p.OwnIdea {
			res.Skipped = append(res.Skipped, e.Name)
			continue
		}
		adds = append(adds, add{p, valid, e.OwnIdea})
		res.Added = append(res.Added, ImportCount{Name: e.Name, Items: len(valid), OwnIdea: e.OwnIdea})
	}
	if len(probs) > 0 {
		return ImportResult{}, probs, nil
	}
	if !apply {
		return res, nil, nil
	}
	err = r.st.Tx(ctx, func(tx *store.Store) error {
		for _, a := range adds {
			for _, in := range a.items {
				if _, err := tx.AddItem(ctx, store.Item{PersonID: a.person.ID, Title: in.Title, Link: in.Link, Note: in.Note}); err != nil {
					return err
				}
			}
			if a.ownIdea {
				if err := tx.SetOwnIdea(ctx, a.person.ID, true); err != nil {
					return err
				}
			}
		}
		return nil
	})
	if err != nil {
		return ImportResult{}, nil, err
	}
	return res, nil, nil
}
