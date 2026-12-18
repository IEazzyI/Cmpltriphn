// A mixed NUP can include an add-on for the original edition. Never map that
// add-on into the new edition's AOC index space or rewrite its title ID.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Decision { Include, OtherEdition, Reject }

pub(crate) fn classify(application: u64, base: u64, id: u64) -> Decision {
    let valid = |start: u64| matches!(id.checked_sub(start), Some(1..=2000));
    if valid(base) { return Decision::Include; }
    if application >> 48 == 0x0400 && application & 0xfff == 0
        && application.checked_add(0x1000) == Some(base)
        && id >> 48 == 0x0100
        && valid(base ^ 0x0500_0000_0000_0000)
    {
        return Decision::OtherEdition;
    }
    Decision::Reject
}

#[cfg(test)]
mod tests {
    use super::{classify,Decision::*};
    const GAME:u64 = 0x0400_13C0_0E93_0000;
    const BASE:u64 = 0x0400_13C0_0E93_1000;
    const LEGACY:u64 = 0x0100_13C0_0E93_1000;
    #[test]
    fn reported_mixed_package() {
        assert_eq!(classify(GAME, BASE, 0x010013C00E931001), OtherEdition);
        assert_eq!(classify(GAME, BASE, BASE+1), Include);
        assert_eq!(classify(GAME, LEGACY, LEGACY+1), Include);
    }
    #[test]
    fn unrelated_and_invalid_still_rejected() {
        for id in [0, BASE, BASE+2001, LEGACY, LEGACY+2001, LEGACY+0x2001, u64::MAX] {
            assert_eq!(classify(GAME,BASE,id), Reject);
        }
        assert_eq!(classify(GAME,BASE+0x2000,LEGACY+0x2001),Reject);
        assert_eq!(classify(GAME,BASE,BASE+2000),Include);
        assert_eq!(classify(GAME,BASE,LEGACY+2000),OtherEdition);
    }
}
