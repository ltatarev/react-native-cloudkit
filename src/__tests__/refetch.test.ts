import { refetchZone } from '../index';

const mockRefetchZone = jest.fn();

jest.mock('react-native-nitro-modules', () => ({
  NitroModules: {
    createHybridObject: () => ({
      refetchZone: (...args: unknown[]) => mockRefetchZone(...args),
    }),
  },
}));

describe('refetchZone', () => {
  const zone = { name: 'library', scope: 'private' } as const;

  beforeEach(() => {
    mockRefetchZone.mockReset().mockResolvedValue(undefined);
  });

  it('starts fresh unless the app asks to resume', async () => {
    await refetchZone(zone);
    await refetchZone(zone, {});
    await refetchZone(zone, { resume: false });

    expect(mockRefetchZone.mock.calls.map(([, resume]) => resume)).toEqual([
      false,
      false,
      false,
    ]);
  });

  it('passes the zone and resume to native', async () => {
    await refetchZone(
      { name: 'list-1', owner: '_abc', scope: 'shared' },
      { resume: true }
    );

    expect(mockRefetchZone).toHaveBeenCalledWith(
      { name: 'list-1', owner: '_abc', scope: 'shared' },
      true
    );
  });

  it('rejects with a CloudKitError', async () => {
    mockRefetchZone.mockRejectedValue(new Error('boom'));

    await expect(refetchZone(zone, { resume: true })).rejects.toMatchObject({
      name: 'CloudKitError',
    });
  });
});
