using Flickit.Core;

namespace Flickit.App;

/// <summary>
/// Manages the see-through Windows desk: one borderless, always-on-top <see cref="CardWindow"/>
/// per received item, so empty desk space is naturally click-through.
/// </summary>
public sealed class DeskOverlayManager
{
    public const int MaxCards = 50;
    readonly List<CardWindow> cards = [];
    bool deskVisible = true;

    public bool IsDeskVisible => deskVisible;
    public int CardCount => cards.Count;

    public void AddItem(ReceivedItem item, NormalizedPoint landing)
    {
        while (cards.Count >= MaxCards)
        {
            var oldest = cards[0];
            cards.RemoveAt(0);
            oldest.Close();
        }

        // A new item always shows: if the desk was hidden, show it again with every card on it.
        ShowDesk();

        var card = new CardWindow(item, landing, onRemove: RemoveCard);
        cards.Add(card);
        // Shown without activating, so a received item doesn't take the keyboard from another app.
        card.AppWindow.Show(false);
    }

    public void ShowDesk()
    {
        if (deskVisible) return;
        deskVisible = true;
        foreach (var card in cards) card.AppWindow.Show(false);
    }

    public void ToggleDesk()
    {
        deskVisible = !deskVisible;
        foreach (var card in cards)
        {
            if (deskVisible) card.AppWindow.Show(false);
            else card.AppWindow.Hide();
        }
    }

    public void ClearDesk()
    {
        var copy = cards.ToArray();
        cards.Clear();
        foreach (var card in copy) card.Close();
    }

    void RemoveCard(CardWindow card)
    {
        cards.Remove(card);
        card.Close();
    }
}
