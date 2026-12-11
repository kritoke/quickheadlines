import { goto } from '$app/navigation';

/**
 * Centralized navigation service for consistent view switching and URL management.
 * This service ensures all navigation operations use the same logic and maintain
 * proper tab persistence across views.
 */
export class NavigationService {
  /**
   * Get the current tab from URL parameters.
   * @returns The current tab name, or 'all' if not specified
   */
  static getCurrentTab(): string {
    if (typeof window === 'undefined') {
      return 'all';
    }
    const params = new URLSearchParams(window.location.search);
    return params.get('tab') || 'all';
  }

  /**
   * Navigate to the timeline view for the specified tab.
   * @param tab The tab to navigate to (defaults to current tab)
   */
  static async navigateToTimeline(tab: string = this.getCurrentTab()): Promise<void> {
    const encodedTab = encodeURIComponent(tab);
    const url = `/timeline?tab=${encodedTab}`;
    // Use pushState to ensure proper history tracking
    // This ensures the $page effect in timeline page fires correctly
    await goto(url, { replaceState: false });
  }

  /**
   * Navigate to the feed view for the specified tab.
   * @param tab The tab to navigate to (defaults to current tab)  
   */
  static async navigateToFeeds(tab: string = this.getCurrentTab()): Promise<void> {
    const encodedTab = encodeURIComponent(tab);
    const url = `/?tab=${encodedTab}`;
    // Use pushState to ensure proper history tracking
    await goto(url, { replaceState: false });
  }

  /**
   * Navigate to the global timeline (all tabs).
   * `?tab=all` is explicit: a bare URL falls back to the stored tab.
   */
  static async navigateToGlobalTimeline(): Promise<void> {
    await goto('/timeline?tab=all', { replaceState: true });
  }

  /**
   * Navigate to the global feed view (all tabs).
   * `?tab=all` is explicit: a bare `/` falls back to the stored tab.
   */
  static async navigateToGlobalFeeds(): Promise<void> {
    await goto('/?tab=all', { replaceState: true });
  }

  /**
   * Toggle between feed and timeline views while preserving the current tab.
   */
  static async toggleView(): Promise<void> {
    const currentTab = this.getCurrentTab();
    const isOnTimeline = typeof window !== 'undefined' && window.location.pathname.startsWith('/timeline');
    
    if (isOnTimeline) {
      await this.navigateToFeeds(currentTab);
    } else {
      await this.navigateToTimeline(currentTab);
    }
  }
}