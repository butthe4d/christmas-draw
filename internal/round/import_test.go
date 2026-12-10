package round

import (
	"context"
	"errors"
	"reflect"
	"testing"

	"github.com/butthe4d/christmas-draw/internal/locale"
)

func TestParseWishes(t *testing.T) {
	text := "Maciej: szalik, woda po goleniu, pomysł  własny\n" +
		"\n" +
		"  Ania :książka,, kubek  \r\n" +
		"Tomek: Własny pomysł\n" +
		"Ola: OWN IDEA, skarpety\n"
	got, probs := ParseWishes(text)
	if len(probs) != 0 {
		t.Fatalf("problems: %v", probs)
	}
	want := []ImportEntry{
		{Line: 1, Name: "Maciej", Items: []ItemInput{{Title: "szalik"}, {Title: "woda po goleniu"}}, OwnIdea: true},
		{Line: 3, Name: "Ania", Items: []ItemInput{{Title: "książka"}, {Title: "kubek"}}},
		{Line: 4, Name: "Tomek", OwnIdea: true},
		{Line: 5, Name: "Ola", Items: []ItemInput{{Title: "skarpety"}}, OwnIdea: true},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got  %+v\nwant %+v", got, want)
	}
}

func TestParseWishesProblems(t *testing.T) {
	_, probs := ParseWishes("Maciej szalik\nAnia:\n: kubek\nTomek: a\nTomek: b\n")
	want := []locale.Msg{
		locale.M("import.line_format", "line", "1"),
		locale.M("import.line_no_wishes", "line", "2"),
		locale.M("import.line_format", "line", "3"),
		locale.M("import.duplicate_name", "line", "5", "name", "Tomek"),
	}
	if !reflect.DeepEqual(probs, want) {
		t.Fatalf("got  %+v\nwant %+v", probs, want)
	}
	if _, probs := ParseWishes("\n \n"); !reflect.DeepEqual(probs, []locale.Msg{locale.M("import.empty")}) {
		t.Fatalf("empty input: %+v", probs)
	}
}

func itemTitles(t *testing.T, r *Round, name string) []string {
	t.Helper()
	ps, err := r.st.People(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range ps {
		if p.Name == name {
			its, err := r.st.Items(context.Background(), p.ID)
			if err != nil {
				t.Fatal(err)
			}
			out := []string{}
			for _, it := range its {
				out = append(out, it.Title)
			}
			return out
		}
	}
	t.Fatalf("no person %s", name)
	return nil
}

func TestImportWishesAddsAndSkips(t *testing.T) {
	r, st, _, _ := newTestRound(t, defaultYAML)
	mustSync(t, r)
	ctx := context.Background()
	ps, _ := st.People(ctx)
	for _, p := range ps {
		if p.Name == "Ania" {
			if err := r.AddItem(ctx, p.Token, ItemInput{Title: "her own"}); err != nil {
				t.Fatal(err)
			}
		}
	}
	entries, _ := ParseWishes("Maciej: szalik, kubek\nAnia: książka")
	res, probs, err := r.ImportWishes(ctx, entries, true)
	if err != nil || len(probs) != 0 {
		t.Fatalf("err %v probs %v", err, probs)
	}
	want := ImportResult{Added: []ImportCount{{Name: "Maciej", Items: 2}}, Skipped: []string{"Ania"}}
	if !reflect.DeepEqual(res, want) {
		t.Fatalf("got %+v want %+v", res, want)
	}
	if got := itemTitles(t, r, "Maciej"); !reflect.DeepEqual(got, []string{"szalik", "kubek"}) {
		t.Fatalf("Maciej items %v", got)
	}
	if got := itemTitles(t, r, "Ania"); !reflect.DeepEqual(got, []string{"her own"}) {
		t.Fatalf("Ania items %v", got)
	}
}

func ownIdeaOf(t *testing.T, r *Round, name string) bool {
	t.Helper()
	ps, err := r.st.People(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range ps {
		if p.Name == name {
			return p.OwnIdea
		}
	}
	t.Fatalf("no person %s", name)
	return false
}

// The own-idea phrase marks the person, not an item; a line with only the
// phrase still counts as a list (no "empty list" for the draw), and a person
// already marked is skipped like one with items.
func TestImportWishesOwnIdea(t *testing.T) {
	r, st, _, _ := newTestRound(t, defaultYAML)
	mustSync(t, r)
	ctx := context.Background()
	ps, _ := st.People(ctx)
	for _, p := range ps {
		if p.Name == "Ania" {
			if err := r.SetOwnIdea(ctx, p.Token, true); err != nil {
				t.Fatal(err)
			}
		}
	}
	entries, _ := ParseWishes("Maciej: szalik, pomysł własny\nTomek: own idea\nAnia: książka")
	res, probs, err := r.ImportWishes(ctx, entries, true)
	if err != nil || len(probs) != 0 {
		t.Fatalf("err %v probs %v", err, probs)
	}
	want := ImportResult{Added: []ImportCount{{Name: "Maciej", Items: 1, OwnIdea: true}, {Name: "Tomek", OwnIdea: true}}, Skipped: []string{"Ania"}}
	if !reflect.DeepEqual(res, want) {
		t.Fatalf("got %+v want %+v", res, want)
	}
	if got := itemTitles(t, r, "Maciej"); !reflect.DeepEqual(got, []string{"szalik"}) {
		t.Fatalf("Maciej items %v", got)
	}
	if got := itemTitles(t, r, "Tomek"); len(got) != 0 {
		t.Fatalf("Tomek items %v", got)
	}
	if !ownIdeaOf(t, r, "Maciej") || !ownIdeaOf(t, r, "Tomek") {
		t.Fatal("own idea not set")
	}
	empty, err := r.withoutItems(ctx)
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range empty {
		if p.Name == "Tomek" || p.Name == "Ania" {
			t.Fatalf("%s counted as an empty list", p.Name)
		}
	}
}

func TestImportWishesPreviewWritesNothing(t *testing.T) {
	r, _, _, _ := newTestRound(t, defaultYAML)
	mustSync(t, r)
	entries, _ := ParseWishes("Maciej: szalik")
	res, probs, err := r.ImportWishes(context.Background(), entries, false)
	if err != nil || len(probs) != 0 {
		t.Fatalf("err %v probs %v", err, probs)
	}
	if !reflect.DeepEqual(res.Added, []ImportCount{{Name: "Maciej", Items: 1}}) {
		t.Fatalf("preview %+v", res)
	}
	if got := itemTitles(t, r, "Maciej"); len(got) != 0 {
		t.Fatalf("preview wrote %v", got)
	}
}

func TestImportWishesProblemsWriteNothing(t *testing.T) {
	r, _, _, _ := newTestRound(t, defaultYAML)
	mustSync(t, r)
	long := make([]byte, 201)
	for i := range long {
		long[i] = 'x'
	}
	entries, _ := ParseWishes("Maciej: szalik\nZenek: kubek\nTomek: " + string(long))
	_, probs, err := r.ImportWishes(context.Background(), entries, true)
	if err != nil {
		t.Fatal(err)
	}
	want := []locale.Msg{
		locale.M("import.unknown_name", "line", "2", "name", "Zenek"),
		locale.M("import.item_invalid", "line", "3", "name", "Tomek", "problem", locale.T("en", "item.title_too_long", nil)),
	}
	if !reflect.DeepEqual(probs, want) {
		t.Fatalf("got  %+v\nwant %+v", probs, want)
	}
	if got := itemTitles(t, r, "Maciej"); len(got) != 0 {
		t.Fatalf("wrote despite problems: %v", got)
	}
}

func TestImportWishesNotEditableAfterDraw(t *testing.T) {
	r, st, _, _ := newTestRound(t, defaultYAML)
	mustSync(t, r)
	setState(t, st, Drawn)
	entries, _ := ParseWishes("Maciej: szalik")
	_, _, err := r.ImportWishes(context.Background(), entries, true)
	if !errors.Is(err, ErrNotEditable) {
		t.Fatalf("err %v", err)
	}
}

func TestParseWishesSkipsComments(t *testing.T) {
	got, probs := ParseWishes("# one line per person\n  # Name: wish, wish\nMaciej: szalik\n")
	if len(probs) != 0 || len(got) != 1 || got[0].Line != 3 {
		t.Fatalf("got %+v probs %v", got, probs)
	}
}
