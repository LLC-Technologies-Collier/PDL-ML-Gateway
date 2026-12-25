package PDL::ML::Gateway::GeminiAdapter;

use 5.016;
use strict;
use warnings;
use JSON::PP qw(encode_json decode_json);

our $VERSION = '0.016';

sub new {
  my ($class, %args) = @_;
  return bless \%args, $class;
}

sub _normalize_schema {
  my ($node) = @_;
  return $node unless ref($node);
  if (ref($node) eq 'ARRAY') {
    return [ map { _normalize_schema($_) } @$node ];
  }
  if (ref($node) eq 'HASH') {
    my %copy;
    for my $k (keys %$node) {
      if ($k eq 'type' && defined $node->{$k} && !ref($node->{$k})) {
        $copy{$k} = lc($node->{$k});
      } else {
        $copy{$k} = _normalize_schema($node->{$k});
      }
    }
    return \%copy;
  }
  return $node;
}

sub gemini_to_openai_request {
  my ($self, $data, $model, $stream) = @_;
  $data ||= {};
  my $core = (ref($data->{request}) eq 'HASH') ? $data->{request} : $data;

  my @messages;
  if ($core->{systemInstruction} && ref($core->{systemInstruction}{parts}) eq 'ARRAY') {
    my $sys_text = join('', map { $_->{text} // '' } @{ $core->{systemInstruction}{parts} });
    push @messages, { role => 'system', content => $sys_text } if length $sys_text;
  }

  my $call_seq = 0;
  if (ref($core->{contents}) eq 'ARRAY') {
    for my $item (@{ $core->{contents} }) {
      my $role = lc($item->{role} // 'user');
      $role = 'assistant' if $role eq 'model';
      my @text_parts;
      my @tool_calls;
      my @tool_responses;

      if (ref($item->{parts}) eq 'ARRAY') {
        for my $p (@{ $item->{parts} }) {
          next unless ref($p) eq 'HASH';
          if (defined $p->{text}) {
            push @text_parts, $p->{text};
          } elsif (ref($p->{functionCall}) eq 'HASH') {
            my $fc = $p->{functionCall};
            $call_seq++;
            push @tool_calls, {
              id       => $fc->{id} // "call_$call_seq",
              type     => 'function',
              function => {
                name      => $fc->{name} // '',
                arguments => ref($fc->{args}) ? encode_json($fc->{args}) : ($fc->{args} // '{}'),
              },
            };
          } elsif (ref($p->{functionResponse}) eq 'HASH') {
            my $fr = $p->{functionResponse};
            push @tool_responses, {
              role         => 'tool',
              tool_call_id => $fr->{id} // $fr->{name} // "call_$call_seq",
              name         => $fr->{name} // '',
              content      => ref($fr->{response}) ? encode_json($fr->{response}) : ($fr->{response} // ''),
            };
          }
        }
      } elsif (defined $item->{text}) {
        push @text_parts, $item->{text};
      }

      if (@tool_calls) {
        my %msg = (role => 'assistant', tool_calls => \@tool_calls);
        $msg{content} = join('', @text_parts) if @text_parts;
        push @messages, \%msg;
      } elsif (@tool_responses) {
        push @messages, @tool_responses;
      } else {
        push @messages, { role => $role, content => join('', @text_parts) };
      }
    }
  } elsif (defined $core->{prompt}) {
    push @messages, { role => 'user', content => $core->{prompt} };
  }

  my $cfg = (ref($core->{generationConfig}) eq 'HASH') ? $core->{generationConfig} : {};
  my %req = (
    model    => $model // $core->{model} // '',
    messages => \@messages,
  );
  $req{stream}      = \1 if $stream;
  $req{max_tokens}  = $cfg->{maxOutputTokens} if defined $cfg->{maxOutputTokens};
  $req{temperature} = $cfg->{temperature}     if defined $cfg->{temperature};
  $req{top_p}       = $cfg->{topP}            if defined $cfg->{topP};
  $req{stop}        = $cfg->{stopSequences}   if defined $cfg->{stopSequences};
  $req{seed}        = $cfg->{seed}            if defined $cfg->{seed};

  if (ref($core->{tools}) eq 'ARRAY') {
    my @oai_tools;
    for my $t (@{ $core->{tools} }) {
      next unless ref($t) eq 'HASH' && ref($t->{functionDeclarations}) eq 'ARRAY';
      for my $fd (@{ $t->{functionDeclarations} }) {
        next unless ref($fd) eq 'HASH' && defined $fd->{name};
        my %fn = (name => $fd->{name});
        $fn{description} = $fd->{description} if defined $fd->{description};
        my $schema = $fd->{parameters} // $fd->{parametersJsonSchema};
        $fn{parameters}  = _normalize_schema($schema) if defined $schema;
        push @oai_tools, { type => 'function', function => \%fn };
      }
    }
    $req{tools} = \@oai_tools if @oai_tools;
  }

  return \%req;
}

sub _build_gemini_parts {
  my ($msg) = @_;
  my @parts;
  if (defined $msg->{reasoning_content} && length $msg->{reasoning_content}) {
    push @parts, { text => $msg->{reasoning_content}, thought => \1 };
  }
  my $text = defined $msg->{content} ? $msg->{content} : $msg->{text};
  if (defined $text && length $text) {
    push @parts, { text => $text };
  }
  if (ref($msg->{tool_calls}) eq 'ARRAY') {
    for my $tc (@{ $msg->{tool_calls} }) {
      next unless ref($tc) eq 'HASH' && ref($tc->{function}) eq 'HASH';
      my $args = $tc->{function}{arguments};
      my $parsed = (defined $args && !ref($args)) ? eval { decode_json($args) } : $args;
      $parsed = {} unless ref($parsed) eq 'HASH';
      push @parts, {
        functionCall => {
          name => $tc->{function}{name} // '',
          args => $parsed,
        },
      };
    }
  }
  push @parts, { text => '' } unless @parts;
  return \@parts;
}

sub openai_to_gemini_response {
  my ($self, $openai) = @_;
  $openai ||= {};
  my $choice = (ref($openai->{choices}) eq 'ARRAY' && @{ $openai->{choices} })
    ? $openai->{choices}[0]
    : {};
  my $msg   = (ref($choice->{message}) eq 'HASH') ? $choice->{message} : { text => $choice->{text} };
  my $usage = (ref($openai->{usage}) eq 'HASH') ? $openai->{usage} : {};

  my $finish = 'STOP';
  if (defined $choice->{finish_reason}) {
    $finish = 'MAX_TOKENS' if $choice->{finish_reason} eq 'length';
  }

  return {
    candidates => [
      {
        content => {
          parts => _build_gemini_parts($msg),
          role  => 'model',
        },
        finishReason => $finish,
        index        => 0,
      },
    ],
    usageMetadata => {
      promptTokenCount     => $usage->{prompt_tokens}     // 0,
      candidatesTokenCount => $usage->{completion_tokens} // 0,
      totalTokenCount      => $usage->{total_tokens}      // 0,
    },
  };
}

sub openai_chunk_to_gemini_chunk {
  my ($self, $chunk) = @_;
  $chunk ||= {};
  my $choice = (ref($chunk->{choices}) eq 'ARRAY' && @{ $chunk->{choices} })
    ? $chunk->{choices}[0]
    : {};
  my $delta = (ref($choice->{delta}) eq 'HASH') ? $choice->{delta} : {};
  my $done  = defined $choice->{finish_reason};

  my $out = {
    candidates => [
      {
        content => {
          parts => _build_gemini_parts($delta),
          role  => 'model',
        },
        index => 0,
      },
    ],
  };
  $out->{candidates}[0]{finishReason} = ($choice->{finish_reason} eq 'length' ? 'MAX_TOKENS' : 'STOP') if $done;
  if ($done && ref($chunk->{usage}) eq 'HASH') {
    $out->{usageMetadata} = {
      promptTokenCount     => $chunk->{usage}{prompt_tokens}     // 0,
      candidatesTokenCount => $chunk->{usage}{completion_tokens} // 0,
      totalTokenCount      => $chunk->{usage}{total_tokens}      // 0,
    };
  }
  return $out;
}

1;

__END__

=head1 NAME

PDL::ML::Gateway::GeminiAdapter - Translate Gemini generateContent API requests to and from OpenAI chat format

=cut
