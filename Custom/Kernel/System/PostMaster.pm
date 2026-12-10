# --
# OTOBO is a web-based ticketing system for service organisations.
# --
# Copyright (C) 2001-2020 OTRS AG, https://otrs.com/
# Copyright (C) 2019-2026 Rother OSS GmbH, https://otobo.io/
# --
# $origin: otobo - c97c9887474474c6e43b5b4ef0b782ccae2c9c30 - Kernel/System/PostMaster.pm
# --
# This program is free software: you can redistribute it and/or modify it under
# the terms of the GNU General Public License as published by the Free Software
# Foundation, either version 3 of the License, or (at your option) any later version.
# This program is distributed in the hope that it will be useful, but WITHOUT
# ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
# FOR A PARTICULAR PURPOSE. See the GNU General Public License for more details.
# You should have received a copy of the GNU General Public License
# along with this program. If not, see <https://www.gnu.org/licenses/>.
# --

package Kernel::System::PostMaster;

use strict;
use warnings;

# core modules

# CPAN modules

# OTOBO modules
use Kernel::System::EmailParser           ();
# Rother OSS / DiscreteSystemAddresses
use Kernel::System::PostMaster::AddressPool;
# EO DiscreteSystemAddresses
use Kernel::System::PostMaster::DestQueue ();
use Kernel::System::PostMaster::NewTicket ();
use Kernel::System::PostMaster::FollowUp  ();
use Kernel::System::PostMaster::Reject    ();
use Kernel::System::VariableCheck         qw(IsHashRefWithData);

our %ObjectManagerFlags = (
    NonSingleton => 1,
);

our @ObjectDependencies = (
    'Kernel::Config',
    'Kernel::System::DynamicField',
# Rother OSS / DiscreteSystemAddresses
    'Kernel::System::LinkObject',
    'Kernel::System::Log',
# EO DiscreteSystemAddresses
    'Kernel::System::Main',
    'Kernel::System::Queue',
    'Kernel::System::State',
    'Kernel::System::Ticket',
    'Kernel::System::Ticket::Article',
    'Kernel::System::EmailAddress',
);

=head1 NAME

Kernel::System::PostMaster - postmaster lib

=head1 DESCRIPTION

All postmaster functions. E. g. to process emails.

=head1 PUBLIC INTERFACE

=head2 new()

Don't use the constructor directly, use the ObjectManager instead:

    my $PostMasterObject = $Kernel::OM->Create(
        'Kernel::System::PostMaster',
        ObjectParams => {
            CommunicationLogObject => $CommunicationLogObject,
            Email                  => \@EmailLines,
            Trusted                => 1, # 1|0 ignore X-OTOBO header if false
        },
    );

=cut

sub new {
    my ( $Type, %Param ) = @_;

    # allocate new hash for object
    my $Self = bless {}, $Type;

    # check needed parameters
    $Self->{Email}                  = $Param{Email}                  || die "Got no Email!";
    $Self->{CommunicationLogObject} = $Param{CommunicationLogObject} || die "Got no CommunicationLogObject!";

# Rother OSS / DiscreteSystemAddresses
    $Self->{OriginCommunicationLogObject} = $Self->{CommunicationLogObject};
# EO DiscreteSystemAddresses

    # create needed objects
    $Self->{ParserObject} = Kernel::System::EmailParser->new(
        Email => $Param{Email},
    );
    $Self->{DestQueueObject} = Kernel::System::PostMaster::DestQueue->new( %{$Self} );
    $Self->{NewTicketObject} = Kernel::System::PostMaster::NewTicket->new( %{$Self} );
    $Self->{FollowUpObject}  = Kernel::System::PostMaster::FollowUp->new( %{$Self} );
    $Self->{RejectObject}    = Kernel::System::PostMaster::Reject->new( %{$Self} );

# Rother OSS / DiscreteSystemAddresses
#    $Self->{DestQueueObject} = Kernel::System::PostMaster::DestQueue->new( %{$Self} );
#    $Self->{NewTicketObject} = Kernel::System::PostMaster::NewTicket->new( %{$Self} );
#    $Self->{FollowUpObject}  = Kernel::System::PostMaster::FollowUp->new( %{$Self} );
#    $Self->{RejectObject}    = Kernel::System::PostMaster::Reject->new( %{$Self} );
    $Self->_CreateMailObjects(
        Data => $Self,
    );
# EO DiscreteSystemAddresses

    # check needed config options
    my $ConfigObject = $Kernel::OM->Get('Kernel::Config');
    for my $Option (qw(PostmasterUserID PostmasterX-Header)) {
        $Self->{$Option} = $ConfigObject->Get($Option)
            || die "Found no '$Option' option in configuration!";
    }

    # should I use X-OTOBO headers?
    $Self->{Trusted} = $Param{Trusted} // 1;

    if ( $Self->{Trusted} ) {

        # get dynamic field objects
        my $DynamicFieldObject = $Kernel::OM->Get('Kernel::System::DynamicField');

        # add Dynamic Field headers
        my $DynamicFields = $DynamicFieldObject->DynamicFieldList(
            Valid      => 1,
            ObjectType => [ 'Ticket', 'Article' ],
            ResultType => 'HASH',
        );

        # create a lookup table
        my %HeaderLookup = map { $_ => 1 } @{ $Self->{'PostmasterX-Header'} };

        for my $DynamicField ( values %$DynamicFields ) {
            for my $Header (
                'X-OTOBO-DynamicField-' . $DynamicField,
                'X-OTOBO-FollowUp-DynamicField-' . $DynamicField,
                )
            {

                # only add the header if is not alreday in the config
                if ( !$HeaderLookup{$Header} ) {
                    push @{ $Self->{'PostmasterX-Header'} }, $Header;
                }
            }
        }
    }

    return $Self;
}

=head2 Run()

to execute the run process

    my ($RetCode, $TicketID) = $PostMasterObject->Run(
        Queue   => 'Junk',  # optional, specify target queue for new tickets
        QueueID => 1,       # optional, specify target queue for new tickets
    );

An empty list is returned in case of an error.

The first returned value indicates what has been done.

    0 = error (also undefined)
    1 = new ticket created
    2 = follow up / open/reopen
    3 = follow up / close -> new ticket
    4 = follow up / close -> reject
    5 = ignored (because of X-OTOBO-Ignore header)

When there is a new or followup ticket then this ticket id is returned as the second value.

=cut

sub Run {
    my ( $Self, %Param ) = @_;

    my @Return;

    # ConfigObject section / get params
# Rother OSS / DiscreteSystemAddresses
#   my $GetParam = $Self->GetEmailParams();
#
#    # check if follow up
#    my ( $Tn, $TicketID ) = $Self->CheckFollowUp( GetParam => $GetParam );

    my $GetParam = $Param{EmailParams} || $Self->GetEmailParams();

    my ( $Tn, $TicketID );
# EO DiscreteSystemAddresses

    # get config objects
    my $ConfigObject = $Kernel::OM->Get('Kernel::Config');

# Rother OSS / DiscreteSystemAddresses
    my $LinkObject = $Kernel::OM->Get('Kernel::System::LinkObject');

    my @TicketIDsToLink;
    if ( !$Param{AddressPool} ) {
        ( $Tn, $TicketID ) = $Self->CheckFollowUp( GetParam => $GetParam );
# EO DiscreteSystemAddresses

        # Run the PreFilterModules.
        # These filter modules may modify the email parameters in %GetParam, including
        # the body and the attachments.
        if ( ref $ConfigObject->Get('PostMaster::PreFilterModule') eq 'HASH' ) {

            my %Jobs = %{ $ConfigObject->Get('PostMaster::PreFilterModule') };

            # get main objects
            my $MainObject = $Kernel::OM->Get('Kernel::System::Main');

            JOB:
            for my $Job ( sort keys %Jobs ) {

                return unless $MainObject->Require( $Jobs{$Job}->{Module} );

                # Note that passing ParserObject to the constructor of the filter object
                # allows the filter to modify the message itself. This is used in SMIME decryption.
                my $FilterObject = $Jobs{$Job}->{Module}->new(
                    %{$Self},
                );

                if ( !$FilterObject ) {
                    $Self->{CommunicationLogObject}->ObjectLog(
                        ObjectLogType => 'Message',
                        Priority      => 'Error',
                        Key           => 'Kernel::System::PostMaster',
                        Value         => "new() of PreFilterModule $Jobs{$Job}->{Module} not successfully!",
                    );
                    next JOB;
                }

                # modify params
                my $Run = $FilterObject->Run(
                    GetParam  => $GetParam,
                    JobConfig => $Jobs{$Job},
                    TicketID  => $TicketID,
                    UserID    => $Self->{PostmasterUserID},
# Rother OSS / DiscreteSystemAddresses
                    QueueID   => $Param{QueueID},
# EO DiscreteSystemAddresses
                );
                if ( !$Run ) {
                    $Self->{CommunicationLogObject}->ObjectLog(
                        ObjectLogType => 'Message',
                        Priority      => 'Error',
                        Key           => 'Kernel::System::PostMaster',
                        Value         => "Execute Run() of PreFilterModule $Jobs{$Job}->{Module} not successfully!",
                    );
                }
            }
        }

        # should I ignore the incoming mail?
        if ( $GetParam->{'X-OTOBO-Ignore'} && $GetParam->{'X-OTOBO-Ignore'} =~ /(yes|true)/i ) {
            $Self->{CommunicationLogObject}->ObjectLog(
                ObjectLogType => 'Message',
                Priority      => 'Info',
                Key           => 'Kernel::System::PostMaster',
                Value         =>
                    "Ignored Email (From: $GetParam->{'From'}, Message-ID: $GetParam->{'Message-ID'}) "
                    . "because the X-OTOBO-Ignore is set (X-OTOBO-Ignore: $GetParam->{'X-OTOBO-Ignore'}).",
            );

            return (5);
        }

        #
        # ticket section
        #

        # check if follow up (again, with new GetParam)
        ( $Tn, $TicketID ) = $Self->CheckFollowUp( GetParam => $GetParam );

# Rother OSS / DiscreteSystemAddresses

        # build mail address list
        my @AddressedPools = $Self->{AddressPoolObject}->FilterPools(
            Params => $GetParam,
        );

        if ( @AddressedPools ) {
            # get the Pool for QueueID from MailAccount, in case of dispatching via Queue
            my $MailAccountPool;
            if ( $Param{QueueID} || $Param{Queue} ) {
                my $QueueObject = $Kernel::OM->Get('Kernel::System::Queue');

                $Param{QueueID}      ||= $QueueObject->QueueLookup(
                    Queue   => $Param{Queue},
                );
                my %MailAccountAddress = $QueueObject->GetSystemAddress(
                    QueueID => $Param{QueueID},
                );
                $MailAccountPool       = $Self->{AddressPoolObject}->PoolLookup(
                    Address => $MailAccountAddress{Email},
                );

                # add the Pool, if not addressed
                if ( $MailAccountPool && ( !grep { $_ eq $MailAccountPool } @AddressedPools ) ) {
                    unshift @AddressedPools, $MailAccountPool;
                }
            }

            # if we are reprocessing an email filter out pools which already have an article with this message id
            if ( $GetParam->{IgnoreAddressPools} ) {
                @AddressedPools = grep { !$GetParam->{IgnoreAddressPools}{$_} } @AddressedPools;

                if ( !@AddressedPools ) {
                    $Self->{CommunicationLogObject}->ObjectLog(
                        ObjectLogType => 'Message',
                        Priority      => 'Info',
                        Key           => 'Kernel::System::PostMaster',
                        Value         =>
                            "Ignored Email (From: $GetParam->{'From'}, Message-ID: $GetParam->{'Message-ID'}) "
                            . "because all addressed pools already hold an article for it.",
                    );

                    return (5);
                }
            }

            # for follow-ups
            if ( $TicketID ) {
                my $Pool = $Self->{AddressPoolObject}->PoolLookup(
                    TicketID => $TicketID,
                );

                if ( $Pool ) {
                    if ( grep { $_ eq $Pool } @AddressedPools ) {
                        $Param{AddressPool} = $Pool;
                    }

                    # if a follow up in a not addressed pool exists, look for linked tickets also in the parent run
                    else {
                        $Param{FollowUpTicketID} = $TicketID;
                    }
                }

                # if pools are addressed, non pool tickets are ignored
                else {
                    $Tn       = undef;
                    $TicketID = undef;
                }
            }

            $Param{AddressPool} //= shift @AddressedPools;

            ADDRESS:
            for my $Pool ( @AddressedPools ) {
                next ADDRESS if $Pool eq $Param{AddressPool};

                my %EmailParams  = %{$GetParam};
                my $RecuTicketID = $Self->RecursivePostMasterRun(
                    EmailParams      => \%EmailParams,
                    AddressPool      => $Pool,
                    FollowUpTicketID => $TicketID,
                    QueueID          =>
                        ( $MailAccountPool && $MailAccountPool eq $Pool ) ? $Param{QueueID} : undef,
                );

                push @TicketIDsToLink, $RecuTicketID;
            }

            # take queue by mail account only into consideration for its respective pool
            if ( !$MailAccountPool || $MailAccountPool ne $Param{AddressPool} ) {
                delete $Param{Queue};
                delete $Param{QueueID};
            }

            # set communication log to origin
            $Self->{CommunicationLogObject} = $Self->{OriginCommunicationLogObject};
            $Self->_CreateMailObjects(
                Data => $Self,
            );
        }
    }

    if ( $Param{FollowUpTicketID} ) {
        ( $Tn, $TicketID ) = $Self->{AddressPoolObject}->FindLinkedTicket(
            TicketID    => $Param{FollowUpTicketID},
            AddressPool => $Param{AddressPool},
            UserID      => $Self->{PostmasterUserID},
        );
    }

    if ( $Param{AddressPool} ) {
        $GetParam->{AddressPool} = $Param{AddressPool};

        XQUEUEHEADER:
        for my $XQueueHeader (qw(X-OTOBO-Queue X-OTOBO-FollowUp-Queue)) {

            next XQUEUEHEADER if !$GetParam->{$XQueueHeader};

            my $QueueExist = $Self->{AddressPoolObject}->QueueCheck(
                Queue       => $GetParam->{$XQueueHeader},
                AddressPool => $GetParam->{AddressPool},
            );

            if ( !$QueueExist ) {
                delete( $GetParam->{$XQueueHeader} );
            }
        }
    }

# EO DiscreteSystemAddresses

    # run all PreCreateFilterModules
    if ( ref $ConfigObject->Get('PostMaster::PreCreateFilterModule') eq 'HASH' ) {

        my %Jobs = %{ $ConfigObject->Get('PostMaster::PreCreateFilterModule') };

        my $MainObject = $Kernel::OM->Get('Kernel::System::Main');

        JOB:
        for my $Job ( sort keys %Jobs ) {

            return unless $MainObject->Require( $Jobs{$Job}->{Module} );

            my $FilterObject = $Jobs{$Job}->{Module}->new(
                %{$Self},
            );

            if ( !$FilterObject ) {
                $Self->{CommunicationLogObject}->ObjectLog(
                    ObjectLogType => 'Message',
                    Priority      => 'Error',
                    Key           => 'Kernel::System::PostMaster',
                    Value         => "new() of PreCreateFilterModule $Jobs{$Job}->{Module} not successfully!",
                );
                next JOB;
            }

            # modify params
            my $Run = $FilterObject->Run(
                GetParam  => $GetParam,
                JobConfig => $Jobs{$Job},
                TicketID  => $TicketID,
                UserID    => $Self->{PostmasterUserID},
            );
            if ( !$Run ) {
                $Self->{CommunicationLogObject}->ObjectLog(
                    ObjectLogType => 'Message',
                    Priority      => 'Error',
                    Key           => 'Kernel::System::PostMaster',
                    Value         => "Execute Run() of PreCreateFilterModule $Jobs{$Job}->{Module} not successfully!",
                );
            }
        }
    }

    # check if it's a follow up ...
    if ( $Tn && $TicketID ) {

        # get ticket object
        my $TicketObject = $Kernel::OM->Get('Kernel::System::Ticket');

        # get ticket data
        my %Ticket = $TicketObject->TicketGet(
            TicketID      => $TicketID,
            DynamicFields => 0,
        );

        # get queue object
        my $QueueObject = $Kernel::OM->Get('Kernel::System::Queue');

        # check if it is possible to do the follow up
        # get follow up option (possible or not)
        my $FollowUpPossible = $QueueObject->GetFollowUpOption(
            QueueID => $Ticket{QueueID},
        );

        # get lock option (should be the ticket locked - if closed - after the follow up)
        my $Lock = $QueueObject->GetFollowUpLockOption(
            QueueID => $Ticket{QueueID},
        );

        # get state details
        my %State = $Kernel::OM->Get('Kernel::System::State')->StateGet(
            ID => $Ticket{StateID},
        );

        # Check if we need to treat a bounce e-mail always as a normal follow-up (to reopen the ticket if needed).
        my $BounceEmailAsFollowUp = 0;
        if ( $GetParam->{'X-OTOBO-Bounce'} ) {
            $BounceEmailAsFollowUp = $ConfigObject->Get('PostmasterBounceEmailAsFollowUp');
        }

        # create a new ticket
        if ( !$BounceEmailAsFollowUp && $FollowUpPossible =~ /new ticket/i && $State{TypeName} =~ /^(removed|close)/i )
        {

            $Self->{CommunicationLogObject}->ObjectLog(
                ObjectLogType => 'Message',
                Priority      => 'Info',
                Key           => 'Kernel::System::PostMaster',
                Value         => "Follow up for [$Tn] but follow up not possible ($Ticket{State}). Create new ticket.",
            );

            # send mail && create new article
            # get queue if of From: and To:
            if ( !$Param{QueueID} ) {
                $Param{QueueID} = $Self->{DestQueueObject}->GetQueueID(
                    Params => $GetParam,
                );
            }

            # check if trusted returns a new queue id
            my $TQueueID = $Self->{DestQueueObject}->GetTrustedQueueID(
                Params => $GetParam,
            );
            if ($TQueueID) {
                $Param{QueueID} = $TQueueID;
            }

            # Clean out the old TicketNumber from the subject (see bug#9108).
            # This avoids false ticket number detection on customer replies.
            if ( $GetParam->{Subject} ) {
                $GetParam->{Subject} = $TicketObject->TicketSubjectClean(
                    TicketNumber => $Tn,
                    Subject      => $GetParam->{Subject},
                );
            }

            $TicketID = $Self->{NewTicketObject}->Run(
                InmailUserID     => $Self->{PostmasterUserID},
                GetParam         => $GetParam,
                QueueID          => $Param{QueueID},
                Comment          => "Because the old ticket [$Tn] is '$State{Name}'",
                AutoResponseType => 'auto reply/new ticket',
                LinkToTicketID   => $TicketID,
            );

            return unless $TicketID;

            @Return = ( 3, $TicketID );
        }

        # reject follow up
        elsif ( !$BounceEmailAsFollowUp && $FollowUpPossible =~ /reject/i && $State{TypeName} =~ /^(removed|close)/i ) {

            $Self->{CommunicationLogObject}->ObjectLog(
                ObjectLogType => 'Message',
                Priority      => 'Info',
                Key           => 'Kernel::System::PostMaster',
                Value         => "Follow up for [$Tn] but follow up not possible. Follow up rejected.",
            );

            # send reject mail and add article to ticket
            my $Run = $Self->{RejectObject}->Run(
                TicketID         => $TicketID,
                InmailUserID     => $Self->{PostmasterUserID},
                GetParam         => $GetParam,
                Lock             => $Lock,
                Tn               => $Tn,
                Comment          => 'Follow up rejected.',
                AutoResponseType => 'auto reject',
            );

            return unless $Run;

            @Return = ( 4, $TicketID );
        }

        # create normal follow up
        else {

            my $Run = $Self->{FollowUpObject}->Run(
                TicketID         => $TicketID,
                InmailUserID     => $Self->{PostmasterUserID},
                GetParam         => $GetParam,
                Lock             => $Lock,
                Tn               => $Tn,
                AutoResponseType => 'auto follow up',
            );

            return unless $Run;

            @Return = ( 2, $TicketID );
        }
    }

    # create new ticket
    else {

        if ( $Param{Queue} && !$Param{QueueID} ) {

            # queue lookup if queue name is given
            $Param{QueueID} = $Kernel::OM->Get('Kernel::System::Queue')->QueueLookup(
                Queue => $Param{Queue},
            );
        }

        # get queue from From: or To:
        if ( !$Param{QueueID} ) {
            $Param{QueueID} = $Self->{DestQueueObject}->GetQueueID( Params => $GetParam );
        }

        # check if trusted returns a new queue id
        my $TQueueID = $Self->{DestQueueObject}->GetTrustedQueueID(
            Params => $GetParam,
        );
        if ($TQueueID) {
            $Param{QueueID} = $TQueueID;
        }
        $TicketID = $Self->{NewTicketObject}->Run(
            InmailUserID     => $Self->{PostmasterUserID},
            GetParam         => $GetParam,
            QueueID          => $Param{QueueID},
            AutoResponseType => 'auto reply',
        );

        return unless $TicketID;

        @Return = ( 1, $TicketID );
    }

    # run all PostFilterModules (modify email params)
    if ( ref $ConfigObject->Get('PostMaster::PostFilterModule') eq 'HASH' ) {

        my %Jobs = %{ $ConfigObject->Get('PostMaster::PostFilterModule') };

        # get main objects
        my $MainObject = $Kernel::OM->Get('Kernel::System::Main');

        JOB:
        for my $Job ( sort keys %Jobs ) {

            return unless $MainObject->Require( $Jobs{$Job}->{Module} );

            my $FilterObject = $Jobs{$Job}->{Module}->new(
                %{$Self},
            );

            if ( !$FilterObject ) {
                $Self->{CommunicationLogObject}->ObjectLog(
                    ObjectLogType => 'Message',
                    Priority      => 'Error',
                    Key           => 'Kernel::System::PostMaster',
                    Value         => "new() of PostFilterModule $Jobs{$Job}->{Module} not successfully!",
                );

                next JOB;
            }

            # modify params
            my $Run = $FilterObject->Run(
                TicketID  => $TicketID,
                GetParam  => $GetParam,
                JobConfig => $Jobs{$Job},
                Return    => $Return[0],
                UserID    => $Self->{PostmasterUserID},
            );

            if ( !$Run ) {
                $Self->{CommunicationLogObject}->ObjectLog(
                    ObjectLogType => 'Message',
                    Priority      => 'Error',
                    Key           => 'Kernel::System::PostMaster',
                    Value         => "Execute Run() of PostFilterModule $Jobs{$Job}->{Module} not successfully!",
                );
            }
        }
    }

# Rother OSS / DiscreteSystemAddresses
    # create link of type 'Interdivisional' to tickets
    if ( $Param{AddressPool}
        && ( @TicketIDsToLink || $Param{FollowUpTicketID} || $GetParam->{IgnoreAddressPools} ) ) {

        # add all ticket ids to the return - mainly used for unit tests
        push @Return, @TicketIDsToLink;

        # add the ticket ID of the first ticket
        push @TicketIDsToLink, $Return[1];

        # add the original follow up ID, if it was in a pool not addressed
        if ( $Param{FollowUpTicketID} ) {
            push @TicketIDsToLink, $Param{FollowUpTicketID};
        }

        # if this is an email parsed an additional time, link all previously created tickets
        if ( $GetParam->{IgnoreAddressPools} ) {
            push @TicketIDsToLink, ( values $GetParam->{IgnoreAddressPools}->%* );
        }

        # add all tickets already linked
        my %LinkedTickets = $LinkObject->LinkKeyList(
            Object1 => 'Ticket',
            Key1    => $Param{FollowUpTicketID} || $TicketID,
            Object2 => 'Ticket',
            State   => 'Valid',
            Type    => 'Interdivisional',
            UserID  => $Self->{PostmasterUserID},
        );

        push @TicketIDsToLink, keys %LinkedTickets;

        $Self->{AddressPoolObject}->InterdivisionalTicketLinkAdd(
            TicketIDs => \@TicketIDsToLink,
            UserID    => $Self->{PostmasterUserID},
        );
    }
# EO DiscreteSystemAddresses

    return @Return;
}

=head2 CheckFollowUp()

to detect the ticket number in processing email

    my ($TicketNumber, $TicketID) = $PostMasterObject->CheckFollowUp(
        Subject => 'Re: [Ticket:#123456] Some Subject',
    );

=cut

sub CheckFollowUp {
    my ( $Self, %Param ) = @_;

    # get ticket object
    my $TicketObject = $Kernel::OM->Get('Kernel::System::Ticket');

    # get config objects
    my $ConfigObject = $Kernel::OM->Get('Kernel::Config');

    # Load CheckFollowUp Modules
    my $Jobs = $ConfigObject->Get('PostMaster::CheckFollowUpModule');

    if ( IsHashRefWithData($Jobs) ) {
        my $MainObject = $Kernel::OM->Get('Kernel::System::Main');
        JOB:
        for my $Job ( sort keys %$Jobs ) {
            my $Module = $Jobs->{$Job};

            return if !$MainObject->Require( $Jobs->{$Job}->{Module} );

            my $CheckObject = $Jobs->{$Job}->{Module}->new(
                %{$Self},
            );

            if ( !$CheckObject ) {
                $Self->{CommunicationLogObject}->ObjectLog(
                    ObjectLogType => 'Message',
                    Priority      => 'Error',
                    Key           => 'Kernel::System::PostMaster',
                    Value         => "new() of CheckFollowUp $Jobs->{$Job}->{Module} not successfully!",
                );
                next JOB;
            }
            my $TicketID = $CheckObject->Run(
                %Param,
                UserID => $Self->{PostmasterUserID},
            );
            if ($TicketID) {
                my %Ticket = $TicketObject->TicketGet(
                    TicketID      => $TicketID,
                    DynamicFields => 0,
                );
                if (%Ticket) {

                    $Self->{CommunicationLogObject}->ObjectLog(
                        ObjectLogType => 'Message',
                        Priority      => 'Debug',
                        Key           => 'Kernel::System::PostMaster',
                        Value         =>
                            "Found follow up ticket with TicketNumber '$Ticket{TicketNumber}' and TicketID '$TicketID'.",
                    );

                    return ( $Ticket{TicketNumber}, $TicketID );
                }
            }
        }
    }

    return;
}

=head2 GetEmailParams()

to get all configured PostmasterX-Header email headers

    my %Header = $PostMasterObject->GetEmailParams();

=cut

sub GetEmailParams {
    my ( $Self, %Param ) = @_;

    my %GetParam;

    # parse section
    HEADER:
    for my $Param ( @{ $Self->{'PostmasterX-Header'} } ) {

        # do not scan x-otobo headers if mailbox is not marked as trusted
        next HEADER if ( !$Self->{Trusted} && $Param =~ /^x-otobo/i );

        $GetParam{$Param} = $Self->{ParserObject}->GetParam( WHAT => $Param );

        next HEADER if !$GetParam{$Param};

        $Self->{CommunicationLogObject}->ObjectLog(
            ObjectLogType => 'Message',
            Priority      => 'Debug',
            Key           => 'Kernel::System::PostMaster',
            Value         => "$Param: " . $GetParam{$Param},
        );
    }

    # set compat. headers
    if ( $GetParam{'Message-Id'} ) {
        $GetParam{'Message-ID'} = $GetParam{'Message-Id'};
    }
    if ( $GetParam{'Reply-To'} ) {
        $GetParam{'ReplyTo'} = $GetParam{'Reply-To'};
    }
    if (
        $GetParam{'Mailing-List'}
        || $GetParam{'Precedence'}
        || $GetParam{'X-Loop'}
        || $GetParam{'X-No-Loop'}
        || $GetParam{'X-OTOBO-Loop'}
        || (
            $GetParam{'Auto-Submitted'}
            && substr( $GetParam{'Auto-Submitted'}, 0, 5 ) eq 'auto-'
        )
        )
    {
        $GetParam{'X-OTOBO-Loop'} = 'yes';
    }
    if ( !$GetParam{'X-Sender'} ) {

        # get sender email
        my $EmailAddressObject = $Kernel::OM->Get('Kernel::System::EmailAddress');
        my @EmailAddresses     = $EmailAddressObject->ParseAddressLine(
            Line => $GetParam{From},
        );
        for my $Email (@EmailAddresses) {
            $GetParam{'X-Sender'} = $EmailAddressObject->GetAddress( AddressObject => $Email );
        }
    }

    my $ArticleObject = $Kernel::OM->Get('Kernel::System::Ticket::Article');

    # set sender type if not given
    for my $Key (qw(X-OTOBO-SenderType X-OTOBO-FollowUp-SenderType)) {

        if ( !$GetParam{$Key} ) {
            $GetParam{$Key} = 'customer';
        }

        # check if X-OTOBO-SenderType exists, if not, set customer
        if ( !$ArticleObject->ArticleSenderTypeLookup( SenderType => $GetParam{$Key} ) ) {
            $Self->{CommunicationLogObject}->ObjectLog(
                ObjectLogType => 'Message',
                Priority      => 'Error',
                Key           => 'Kernel::System::PostMaster',
                Value         => "Can't find sender type '$GetParam{$Key}' in db, take 'customer'",
            );
            $GetParam{$Key} = 'customer';
        }
    }

    # Set article customer visibility if not given.
    for my $Key (qw(X-OTOBO-IsVisibleForCustomer X-OTOBO-FollowUp-IsVisibleForCustomer)) {
        if ( !defined $GetParam{$Key} ) {
            $GetParam{$Key} = 1;
        }
    }

    # Get body.
    $GetParam{Body} = $Self->{ParserObject}->GetMessageBody();

    # Get content type, disposition and charset.
    $GetParam{'Content-Type'}        = $Self->{ParserObject}->GetReturnContentType();
    $GetParam{'Content-Disposition'} = $Self->{ParserObject}->GetContentDisposition();
    $GetParam{Charset}               = $Self->{ParserObject}->GetReturnCharset();

    # Get attachments.
    my @Attachments = $Self->{ParserObject}->GetAttachments();
    $GetParam{Attachment} = \@Attachments;

    return \%GetParam;
}

# Rother OSS / DiscreteSystemAddresses

=head2 RecursivePostMasterRun()

Recursive postmaster run for address pool

    my $TicketID = $PostMasterObject->RecursivePostMasterRun(
        EmailParams      => \%EmailParams,  # (optional)
        AddressPool      => 'Pool1',        # (optional)
        FollowUpTicketID => 4,              # (optional)
    );

Return:

    TicketID = 5

=cut

sub RecursivePostMasterRun {
    my ( $Self, %Param ) = @_;

    my $TicketID;

    # get object
    my $ConfigObject = $Kernel::OM->Get('Kernel::Config');

    # create new communication log for every article
    my $CommunicationLogObject = $Kernel::OM->Create(
        'Kernel::System::CommunicationLog',
        ObjectParams => {
            Transport   => 'Email',
            Direction   => 'Incoming',
            AccountType => 'STDIN',
        },
    );
    $CommunicationLogObject->ObjectLogStart( ObjectLogType => 'Message' );

    # create connection details link
    my $OriginConnectionID    = $Self->{OriginCommunicationLogObject}->{Current}->{Connection};
    my $OriginCommunicationID = $Self->{OriginCommunicationLogObject}->{CommunicationID};
    if ( $OriginConnectionID && $OriginCommunicationID ) {

        my $DetailsLink = $ConfigObject->{HttpType} . "://" . $ConfigObject->{FQDN} .
            "/otobo/index.pl?Action=AdminCommunicationLog;Subaction=Zoom;CommunicationID=$OriginCommunicationID;ObjectLogID=$OriginConnectionID";

        $CommunicationLogObject->ObjectLog(
            ObjectLogType => 'Message',
            Priority      => 'Debug',
            Key           => 'Kernel::System::PostMaster::AddressPool::OriginalMail',
            Value         => "For more details see: $DetailsLink",
        );
    }

    # set new communication log
    $Self->{CommunicationLogObject} = $CommunicationLogObject;

    # create needed objects again
    $Self->_CreateMailObjects(
        Data => $Self,
    );

    # set status message
    my $MessageStatus = 'Successful';

    # run post master
    my @Success = eval {
        $Self->Run(
            EmailParams      => $Param{EmailParams},
            AddressPool      => $Param{AddressPool},
            FollowUpTicketID => $Param{FollowUpTicketID},
        );
    };
    if ( !$Success[0] ) {
        $MessageStatus = 'Failed';
    }
    else {
        $TicketID = $Success[1];
    }

    # stop object / communication log
    $CommunicationLogObject->ObjectLogStop(
        ObjectLogType => 'Message',
        Status        => $MessageStatus,
    );
    $CommunicationLogObject->CommunicationStop( Status => 'Successful' );

    return $TicketID;
}

=head2 _CreateMailObjects()

Create new mail objects (DestQueue, NewTicket, FollowUp, Reject, AddressPool)

    $PostMasterObject->_CreateMailObjects(
        Data => $Self,
    );

=cut

sub _CreateMailObjects {
    my ( $Self, %Param ) = @_;

    # check needed stuff
    if ( !$Param{Data} ) {
        $Kernel::OM->Get('Kernel::System::Log')->Log(
            Priority => 'error',
            Message  => "Need Data!",
        );
        return;
    }

    # create mail objects
    $Self->{DestQueueObject}   = Kernel::System::PostMaster::DestQueue->new( $Param{Data}->%* );
    $Self->{NewTicketObject}   = Kernel::System::PostMaster::NewTicket->new( $Param{Data}->%* );
    $Self->{FollowUpObject}    = Kernel::System::PostMaster::FollowUp->new( $Param{Data}->%* );
    $Self->{RejectObject}      = Kernel::System::PostMaster::Reject->new( $Param{Data}->%* );
    $Self->{AddressPoolObject} = Kernel::System::PostMaster::AddressPool->new( $Param{Data}->%* );

    return 1;
}

# EO DiscreteSystemAddresses

1;
