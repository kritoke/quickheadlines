import { describe, it, expect, vi, beforeEach } from 'vitest';

const { goto } = vi.hoisted(() => ({ goto: vi.fn(async () => {}) }));
vi.mock('$app/navigation', () => ({ goto }));

import { NavigationService } from './navigationService';

describe('NavigationService global navigation', () => {
	beforeEach(() => goto.mockClear());

	it('navigates to feeds with an explicit all tab', async () => {
		await NavigationService.navigateToGlobalFeeds();
		expect(goto).toHaveBeenCalledWith('/?tab=all', { replaceState: true });
	});

	it('navigates to the timeline with an explicit all tab', async () => {
		await NavigationService.navigateToGlobalTimeline();
		expect(goto).toHaveBeenCalledWith('/timeline?tab=all', { replaceState: true });
	});
});
